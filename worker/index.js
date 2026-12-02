const CLI_UA_RE = /^(curl|wget|httpie|xh|fetch|libcurl|aria2|python-requests|go-http-client)/i;
const IPV4_RE = /^(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}$/;

const CACHE_TTL_SECONDS = 43200; // 12 hours
const UPSTREAM_TIMEOUT_MS = 4000;

const TYPE_LABELS = {
  isp: '家宽 / 住宅',
  mobile: '移动网络',
  hosting: '机房 / 数据中心',
  business: '商业宽带',
  education: '教育网',
  government: '政企机构',
  bogon: '内网 / 保留地址',
  unknown: '未知',
};

const CORS_HEADERS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Methods': 'GET, OPTIONS',
  'Access-Control-Allow-Headers': 'Content-Type',
};

function jsonResponse(data, status = 200, extraHeaders = {}) {
  return new Response(JSON.stringify(data), {
    status,
    headers: {
      'Content-Type': 'application/json; charset=utf-8',
      ...extraHeaders,
    },
  });
}

function textResponse(text, status = 200, extraHeaders = {}) {
  return new Response(text, {
    status,
    headers: {
      'Content-Type': 'text/plain; charset=utf-8',
      ...extraHeaders,
    },
  });
}

function toFiniteNumber(val) {
  if (val === null || val === undefined || val === '') return null;
  const n = Number(val);
  return Number.isFinite(n) ? n : null;
}

function buildSelfIpPayload(request) {
  const ip = request.headers.get('cf-connecting-ip') || '127.0.0.1';
  const cf = request.cf || {};
  return {
    ip,
    version: ip.includes(':') ? 6 : 4,
    country: cf.country ?? null,
    region: cf.region ?? null,
    city: cf.city ?? null,
    postalCode: cf.postalCode ?? null,
    timezone: cf.timezone ?? null,
    latitude: toFiniteNumber(cf.latitude),
    longitude: toFiniteNumber(cf.longitude),
    asn: cf.asn ?? null,
    org: cf.asOrganization ?? null,
    colo: cf.colo ?? null,
    httpProtocol: cf.httpProtocol ?? null,
    tlsVersion: cf.tlsVersion ?? null,
    userAgent: request.headers.get('user-agent') || null,
  };
}

function formatSelfFullText(info) {
  const locationParts = [info.city, info.region, info.country].filter(Boolean);
  const asnParts = [];
  if (info.asn != null) asnParts.push(`AS${info.asn}`);
  if (info.org) asnParts.push(info.org);

  const lines = [
    `IP:       ${info.ip}`,
    `Location: ${locationParts.length ? locationParts.join(', ') : '-'}`,
    `ASN:      ${asnParts.length ? asnParts.join(' ') : '-'}`,
    `Colo:     ${info.colo || '-'}`,
    `Protocol: ${info.httpProtocol || '-'}`,
    `TLS:      ${info.tlsVersion || '-'}`,
  ];
  return `${lines.join('\n')}\n`;
}

function isCliRequest(request) {
  const ua = request.headers.get('user-agent') || '';
  if (CLI_UA_RE.test(ua)) return true;
  const accept = (request.headers.get('accept') || '').toLowerCase();
  if (accept.includes('text/plain') && !accept.includes('text/html')) return true;
  return false;
}

function parseIPv4(ip) {
  if (!IPV4_RE.test(ip)) return null;
  return ip.split('.').map((part) => Number(part));
}

function parseIPv6(ip) {
  if (!ip || !ip.includes(':')) return null;
  // Reject zone IDs or whitespace
  if (ip.includes('%') || /\s/.test(ip)) return null;

  const doubleColonParts = ip.split('::');
  if (doubleColonParts.length > 2) return null;

  let leftRaw = doubleColonParts[0] ? doubleColonParts[0].split(':') : [];
  let rightRaw = doubleColonParts.length === 2 && doubleColonParts[1]
    ? doubleColonParts[1].split(':')
    : [];

  // Handle IPv4-mapped suffix (e.g. ::ffff:192.0.2.1)
  const convertTailIPv4 = (arr) => {
    if (arr.length === 0) return arr;
    const last = arr[arr.length - 1];
    if (!last.includes('.')) return arr;
    const octets = parseIPv4(last);
    if (!octets) return null;
    const hi = ((octets[0] << 8) | octets[1]).toString(16);
    const lo = ((octets[2] << 8) | octets[3]).toString(16);
    return [...arr.slice(0, -1), hi, lo];
  };

  if (doubleColonParts.length === 2) {
    rightRaw = convertTailIPv4(rightRaw);
    if (!rightRaw) return null;
  } else {
    leftRaw = convertTailIPv4(leftRaw);
    if (!leftRaw) return null;
  }

  const hexRe = /^[0-9a-fA-F]{1,4}$/;
  for (const part of leftRaw) {
    if (!hexRe.test(part)) return null;
  }
  for (const part of rightRaw) {
    if (!hexRe.test(part)) return null;
  }

  let groups;
  if (doubleColonParts.length === 2) {
    const missing = 8 - (leftRaw.length + rightRaw.length);
    if (missing < 1) return null;
    groups = [
      ...leftRaw.map((h) => parseInt(h, 16)),
      ...new Array(missing).fill(0),
      ...rightRaw.map((h) => parseInt(h, 16)),
    ];
  } else {
    if (leftRaw.length !== 8) return null;
    groups = leftRaw.map((h) => parseInt(h, 16));
  }

  return groups;
}

function isIPv4Bogon(o) {
  const [a, b, c] = o;
  if (a === 0) return true; // 0.0.0.0/8
  if (a === 10) return true; // 10.0.0.0/8
  if (a === 100 && b >= 64 && b <= 127) return true; // 100.64.0.0/10 CGNAT
  if (a === 127) return true; // 127.0.0.0/8 loopback
  if (a === 169 && b === 254) return true; // 169.254.0.0/16 link-local
  if (a === 172 && b >= 16 && b <= 31) return true; // 172.16.0.0/12
  if (a === 192 && b === 0 && c === 0) return true; // 192.0.0.0/24
  if (a === 192 && b === 0 && c === 2) return true; // 192.0.2.0/24 TEST-NET-1
  if (a === 192 && b === 168) return true; // 192.168.0.0/16
  if (a === 198 && (b === 18 || b === 19)) return true; // 198.18.0.0/15
  if (a === 198 && b === 51 && c === 100) return true; // 198.51.100.0/24 TEST-NET-2
  if (a === 203 && b === 0 && c === 113) return true; // 203.0.113.0/24 TEST-NET-3
  if (a >= 224) return true; // 224.0.0.0/4 multicast + 240.0.0.0/4 reserved
  return false;
}

function isIPv6Bogon(g) {
  // ::/128 or ::1/128
  if (g[0] === 0 && g[1] === 0 && g[2] === 0 && g[3] === 0 && g[4] === 0 && g[5] === 0 && g[6] === 0 && (g[7] === 0 || g[7] === 1)) {
    return true;
  }
  // ::ffff:0:0/96 IPv4-mapped
  if (g[0] === 0 && g[1] === 0 && g[2] === 0 && g[3] === 0 && g[4] === 0 && g[5] === 0xffff) {
    const v4 = [(g[6] >> 8) & 0xff, g[6] & 0xff, (g[7] >> 8) & 0xff, g[7] & 0xff];
    return isIPv4Bogon(v4);
  }
  // 100::/64 discard
  if (g[0] === 0x0100 && g[1] === 0 && g[2] === 0 && g[3] === 0) return true;
  // 2001:db8::/32 documentation
  if (g[0] === 0x2001 && g[1] === 0x0db8) return true;
  // fc00::/7 ULA
  if ((g[0] & 0xfe00) === 0xfc00) return true;
  // fe80::/10 link-local
  if ((g[0] & 0xffc0) === 0xfe80) return true;
  // ff00::/8 multicast
  if ((g[0] & 0xff00) === 0xff00) return true;
  return false;
}

function makeBogonResult(ip, version) {
  return {
    ip,
    version,
    source: 'local',
    cached: false,
    country: null,
    country_name: null,
    region: null,
    city: null,
    timezone: null,
    latitude: null,
    longitude: null,
    asn: null,
    org: null,
    isp: null,
    type: 'bogon',
    type_label: TYPE_LABELS.bogon,
    flags: {
      bogon: true,
      datacenter: false,
      residential: false,
      mobile: false,
      vpn: false,
      proxy: false,
      tor: false,
      crawler: false,
      abuser: false,
    },
    abuser_score: null,
    risk_level: 'unknown',
  };
}

async function fetchJsonWithTimeout(url, timeoutMs = UPSTREAM_TIMEOUT_MS) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const res = await fetch(url, {
      signal: controller.signal,
      headers: {
        Accept: 'application/json',
        'User-Agent': 'sh.vauntlek.cc-ip-worker/1.0',
      },
    });
    if (!res.ok) return null;
    return await res.json();
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

function parseAsnNumber(val) {
  if (val === null || val === undefined || val === '') return null;
  if (typeof val === 'number') return Number.isFinite(val) ? val : null;
  const match = String(val).match(/^(?:AS)?(\d+)/i);
  return match ? Number(match[1]) : null;
}

function normalizeIpqueryIo(data, requestedIp, version) {
  if (!data || typeof data !== 'object' || !data.location || typeof data.location !== 'object') {
    return null;
  }

  const loc = data.location;
  const ispObj = data.isp && typeof data.isp === 'object' ? data.isp : {};
  const risk = data.risk && typeof data.risk === 'object' ? data.risk : {};

  const datacenter = Boolean(risk.is_datacenter);
  const mobile = Boolean(risk.is_mobile);
  const vpn = Boolean(risk.is_vpn);
  const proxy = Boolean(risk.is_proxy);
  const tor = Boolean(risk.is_tor);

  let type = 'isp';
  if (datacenter) {
    type = 'hosting';
  } else if (mobile) {
    type = 'mobile';
  }
  const residential = type === 'isp' && !datacenter && !mobile;

  const riskScore = toFiniteNumber(risk.risk_score);
  let abuserScore = null;
  if (riskScore !== null) {
    const scoreTag = riskScore >= 70 ? 'High' : riskScore >= 30 ? 'Elevated' : 'Low';
    abuserScore = `${riskScore}/100 (${scoreTag})`;
  }

  let riskLevel = 'low';
  if (tor || (riskScore !== null && riskScore >= 70)) {
    riskLevel = 'high';
  } else if (vpn || proxy || (riskScore !== null && riskScore >= 30)) {
    riskLevel = 'medium';
  }

  return {
    ip: requestedIp,
    version,
    source: 'ipquery.io',
    cached: false,
    country: loc.country_code || null,
    country_name: loc.country || null,
    region: loc.state || null,
    city: loc.city || null,
    timezone: loc.timezone || null,
    latitude: toFiniteNumber(loc.latitude),
    longitude: toFiniteNumber(loc.longitude),
    asn: parseAsnNumber(ispObj.asn),
    org: ispObj.org || ispObj.isp || null,
    isp: ispObj.isp || ispObj.org || null,
    type,
    type_label: TYPE_LABELS[type] || TYPE_LABELS.unknown,
    flags: {
      bogon: false,
      datacenter,
      residential,
      mobile,
      vpn,
      proxy,
      tor,
      crawler: false,
      abuser: riskScore !== null && riskScore >= 70,
    },
    abuser_score: abuserScore,
    risk_level: riskLevel,
  };
}

function normalizeIpapiIs(data, requestedIp, version) {
  if (!data || typeof data !== 'object' || data.error) return null;
  if (!data.location || typeof data.location !== 'object') return null;

  const loc = data.location;
  const asnObj = data.asn && typeof data.asn === 'object' ? data.asn : {};
  const company = data.company && typeof data.company === 'object' ? data.company : {};

  const bogon = Boolean(data.is_bogon);
  const datacenter = Boolean(data.is_datacenter);
  const mobile = Boolean(data.is_mobile);
  const vpn = Boolean(data.is_vpn);
  const proxy = Boolean(data.is_proxy);
  const tor = Boolean(data.is_tor);
  const crawler = Boolean(data.is_crawler);
  const abuser = Boolean(data.is_abuser);

  const rawType = String(company.type || asnObj.type || '').toLowerCase();
  let type = 'unknown';
  if (bogon) {
    type = 'bogon';
  } else if (datacenter || rawType === 'hosting') {
    type = 'hosting';
  } else if (mobile) {
    type = 'mobile';
  } else if (rawType === 'isp') {
    type = 'isp';
  } else if (rawType === 'business') {
    type = 'business';
  } else if (rawType === 'education') {
    type = 'education';
  } else if (rawType === 'government') {
    type = 'government';
  }

  const residential = type === 'isp' && !datacenter && !mobile && !bogon;
  const abuserScore = company.abuser_score || asnObj.abuser_score || null;

  let riskLevel = 'low';
  if (tor || abuser || /\b(very\s+high|high)\b/i.test(String(abuserScore || ''))) {
    riskLevel = 'high';
  } else if (vpn || proxy || /\belevated\b/i.test(String(abuserScore || ''))) {
    riskLevel = 'medium';
  }

  return {
    ip: requestedIp,
    version,
    source: 'ipapi.is',
    cached: false,
    country: loc.country_code || null,
    country_name: loc.country || null,
    region: loc.state || null,
    city: loc.city || null,
    timezone: loc.timezone || null,
    latitude: toFiniteNumber(loc.latitude),
    longitude: toFiniteNumber(loc.longitude),
    asn: toFiniteNumber(asnObj.asn),
    org: company.name || asnObj.org || null,
    isp: asnObj.org || company.name || null,
    type,
    type_label: TYPE_LABELS[type] || TYPE_LABELS.unknown,
    flags: {
      bogon,
      datacenter,
      residential,
      mobile,
      vpn,
      proxy,
      tor,
      crawler,
      abuser,
    },
    abuser_score: abuserScore,
    risk_level: riskLevel,
  };
}

function normalizeIpwhoIs(data, requestedIp, version) {
  if (!data || typeof data !== 'object' || data.success === false) return null;
  const conn = data.connection || {};
  const tz = data.timezone && typeof data.timezone === 'object' ? data.timezone.id : data.timezone;

  return {
    ip: requestedIp,
    version,
    source: 'ipwho.is',
    cached: false,
    country: data.country_code || null,
    country_name: data.country || null,
    region: data.region || null,
    city: data.city || null,
    timezone: tz || null,
    latitude: toFiniteNumber(data.latitude),
    longitude: toFiniteNumber(data.longitude),
    asn: toFiniteNumber(conn.asn),
    org: conn.org || conn.isp || null,
    isp: conn.isp || conn.org || null,
    type: 'unknown',
    type_label: TYPE_LABELS.unknown,
    flags: {
      bogon: false,
      datacenter: false,
      residential: false,
      mobile: false,
      vpn: false,
      proxy: false,
      tor: false,
      crawler: false,
      abuser: false,
    },
    abuser_score: null,
    risk_level: 'unknown',
  };
}

function normalizeIpSb(data, requestedIp, version) {
  if (!data || typeof data !== 'object' || !data.ip) return null;

  return {
    ip: requestedIp,
    version,
    source: 'api.ip.sb',
    cached: false,
    country: data.country_code || null,
    country_name: data.country || null,
    region: data.region || null,
    city: data.city || null,
    timezone: data.timezone || null,
    latitude: toFiniteNumber(data.latitude),
    longitude: toFiniteNumber(data.longitude),
    asn: toFiniteNumber(data.asn),
    org: data.organization || data.asn_organization || data.isp || null,
    isp: data.isp || data.organization || null,
    type: 'unknown',
    type_label: TYPE_LABELS.unknown,
    flags: {
      bogon: false,
      datacenter: false,
      residential: false,
      mobile: false,
      vpn: false,
      proxy: false,
      tor: false,
      crawler: false,
      abuser: false,
    },
    abuser_score: null,
    risk_level: 'unknown',
  };
}

async function lookupUpstream(ip, version) {
  const encoded = encodeURIComponent(ip);

  // 1. Primary: ipquery.io (free HTTPS with geo + ASN + risk/type flags)
  const ipqueryData = await fetchJsonWithTimeout(`https://api.ipquery.io/${encoded}`);
  const norm0 = normalizeIpqueryIo(ipqueryData, ip, version);
  if (norm0) return norm0;

  // 2. Fallback 1: ipapi.is (accepted when full nested location schema is present)
  const ipapiData = await fetchJsonWithTimeout(`https://api.ipapi.is/?q=${encoded}`);
  const norm1 = normalizeIpapiIs(ipapiData, ip, version);
  if (norm1) return norm1;

  // 3. Fallback 2: ipwho.is
  const ipwhoData = await fetchJsonWithTimeout(`https://ipwho.is/${encoded}`);
  const norm2 = normalizeIpwhoIs(ipwhoData, ip, version);
  if (norm2) return norm2;

  // 4. Fallback 3: api.ip.sb
  const ipsbData = await fetchJsonWithTimeout(`https://api.ip.sb/geoip/${encoded}`);
  const norm3 = normalizeIpSb(ipsbData, ip, version);
  if (norm3) return norm3;

  return null;
}

async function handleTargetLookup(rawTarget, ctx) {
  let target;
  try {
    target = decodeURIComponent(rawTarget).trim();
  } catch {
    return jsonResponse({ error: 'invalid_ip' }, 400, {
      ...CORS_HEADERS,
      'Cache-Control': 'no-store',
    });
  }

  // Strip a single trailing slash if present
  if (target.endsWith('/')) {
    target = target.slice(0, -1).trim();
  }

  const v4 = parseIPv4(target);
  const v6 = v4 ? null : parseIPv6(target);

  if (!v4 && !v6) {
    return jsonResponse({ error: 'invalid_ip' }, 400, {
      ...CORS_HEADERS,
      'Cache-Control': 'no-store',
    });
  }

  const version = v4 ? 4 : 6;
  const isBogon = v4 ? isIPv4Bogon(v4) : isIPv6Bogon(v6);

  if (isBogon) {
    return jsonResponse(makeBogonResult(target, version), 200, {
      ...CORS_HEADERS,
      'Cache-Control': `public, max-age=${CACHE_TTL_SECONDS}`,
    });
  }

  // Prefix cache key: /24 for IPv4, /48 for IPv6
  const prefixKey = v4
    ? `${v4[0]}.${v4[1]}.${v4[2]}.0/24`
    : `${v6[0].toString(16).padStart(4, '0')}:${v6[1].toString(16).padStart(4, '0')}:${v6[2].toString(16).padStart(4, '0')}::/48`;
  const cacheRequest = new Request(`https://ip-cache.internal/v1/${encodeURIComponent(prefixKey)}`);

  const cache = typeof caches !== 'undefined' ? caches.default : null;
  if (cache) {
    try {
      const cachedRes = await cache.match(cacheRequest);
      if (cachedRes) {
        const cachedData = await cachedRes.json();
        cachedData.ip = target;
        cachedData.version = version;
        cachedData.cached = true;
        return jsonResponse(cachedData, 200, {
          ...CORS_HEADERS,
          'Cache-Control': `public, max-age=${CACHE_TTL_SECONDS}`,
        });
      }
    } catch {
      // Ignore cache read failures
    }
  }

  const result = await lookupUpstream(target, version);
  if (!result) {
    return jsonResponse({ error: 'upstream_failed', ip: target }, 502, {
      ...CORS_HEADERS,
      'Cache-Control': 'no-store',
    });
  }

  if (cache) {
    const cacheResponse = new Response(JSON.stringify(result), {
      headers: {
        'Content-Type': 'application/json; charset=utf-8',
        'Cache-Control': `public, max-age=${CACHE_TTL_SECONDS}`,
      },
    });
    const putPromise = cache.put(cacheRequest, cacheResponse).catch(() => {});
    if (ctx && typeof ctx.waitUntil === 'function') {
      ctx.waitUntil(putPromise);
    } else {
      await putPromise;
    }
  }

  return jsonResponse(result, 200, {
    ...CORS_HEADERS,
    'Cache-Control': `public, max-age=${CACHE_TTL_SECONDS}`,
  });
}

export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    const { pathname } = url;

    // CORS preflight for /api/ip and /api/ip/*
    if (request.method === 'OPTIONS' && (pathname === '/api/ip' || pathname.startsWith('/api/ip/'))) {
      return new Response(null, {
        status: 204,
        headers: CORS_HEADERS,
      });
    }

    // Route: /api/ip and /api/ip/
    if (pathname === '/api/ip' || pathname === '/api/ip/') {
      if (request.method !== 'GET' && request.method !== 'HEAD') {
        return jsonResponse({ error: 'method_not_allowed' }, 405, CORS_HEADERS);
      }
      const payload = buildSelfIpPayload(request);
      return jsonResponse(payload, 200, {
        ...CORS_HEADERS,
        'Cache-Control': 'no-store',
      });
    }

    // Route: /api/ip/:target
    if (pathname.startsWith('/api/ip/')) {
      if (request.method !== 'GET' && request.method !== 'HEAD') {
        return jsonResponse({ error: 'method_not_allowed' }, 405, CORS_HEADERS);
      }
      const rawTarget = pathname.slice('/api/ip/'.length);
      return handleTargetLookup(rawTarget, ctx);
    }

    // Route: /ip and /ip/
    if (pathname === '/ip' || pathname === '/ip/') {
      const format = (url.searchParams.get('format') || '').toLowerCase();
      const wantJson = url.searchParams.has('json') || format === 'json';
      const wantFull = url.searchParams.has('full') || format === 'full';
      const wantText = url.searchParams.has('text') || format === 'text';

      if (wantJson) {
        return jsonResponse(buildSelfIpPayload(request), 200, {
          'Cache-Control': 'no-store',
        });
      }

      if (wantFull) {
        return textResponse(formatSelfFullText(buildSelfIpPayload(request)), 200, {
          'Cache-Control': 'no-store',
        });
      }

      if (wantText || isCliRequest(request)) {
        const ip = request.headers.get('cf-connecting-ip') || '127.0.0.1';
        return textResponse(`${ip}\n`, 200, {
          'Cache-Control': 'no-store',
        });
      }

      const assetUrl = new URL('/ip', request.url);
      return env.ASSETS.fetch(new Request(assetUrl, request));
    }

    return env.ASSETS.fetch(request);
  },
};
