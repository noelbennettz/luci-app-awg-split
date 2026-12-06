'use strict';
'require baseclass';
'require awg-split.dests as dests';

/*
 * Parser for the two things a user can paste: a vpn:// share link from the
 * AmneziaVPN client, or the text of an AmneziaWG .conf file.
 *
 * Both converge on one object, so the caller never has to care which one it got:
 *
 *   { private_key, addresses[], mtu, dns[], peer: {...}, awg: {...} }
 *
 * Every problem is reported with the line it came from and what to do about it.
 * "Invalid configuration" is not an acceptable answer here - a paste that fails
 * silently is the single most likely complaint about this feature.
 */

/* LuCI defines _() globally in the browser; node --test does not. */
var _ = (typeof window !== 'undefined' && typeof window._ === 'function')
	? window._ : function (s) { return s; };

/* 44 Base64 characters. The last one is normally "=", but a truncated or
 * corrupted link can end in a payload character, which decodes to 33 bytes -
 * that specific case gets its own message instead of "invalid Base64". */
var KEY_RE = /^[A-Za-z0-9+/]{43}[A-Za-z0-9+/=]$/;

function bytesOfKey(value, line, field, errors) {
	var raw;
	if (!KEY_RE.test(value)) {
		errors.push({ line: line, field: field,
			message: _('%s must be 44 Base64 characters (got %d)')
				.format(field, value.length) });
		return;
	}
	try {
		raw = atob(value);
	} catch (e) {
		errors.push({ line: line, field: field,
			message: _('%s is not valid Base64').format(field) });
		return;
	}
	if (raw.length !== 32) {
		errors.push({ line: line, field: field,
			message: _('%s decodes to %d bytes; a key is exactly 32. The share link or the paste is probably truncated.')
				.format(field, raw.length) });
	}
}

/* 10.0.0.1/24 or 2606:4700::/32; a bare address is accepted as a /32 or /128.
 * The address itself is judged by dests.isNetwork, which is the same check the
 * split list uses - a value this pass does not accept would otherwise reach uci,
 * be rejected by the proto handler, and leave a tunnel that never gets an
 * address while the page says "added". */
function cidrProblem(value) {
	if (dests.isNetwork(value))
		return null;
	var slash = value.lastIndexOf('/');
	if (slash > 0) {
		var len = value.slice(slash + 1);
		var max = value.indexOf(':') >= 0 ? 128 : 32;
		if (/^\d{1,3}$/.test(len) && parseInt(len, 10) > max)
			return _('the prefix of %s can only be 0-%d').format(value, max);
	}
	return _('"%s" is not an IP address or network').format(value);
}


function splitList(value) {
	return (value || '').split(/[,\s]+/).filter(function (s) { return s.length > 0; });
}

/* What the AmneziaVPN client calls this connection ("Amsterdam", "Home"). It
 * becomes the display name, so a first paste reads as a server instead of
 * awg0. One line, at most 40 characters - what the rename field accepts and
 * what UCI can hold as a value. */
function cleanLabel(value) {
	var s = String(value === undefined || value === null ? '' : value)
		.replace(/[\r\n\t]+/g, ' ').trim();
	if (s.length > 40)
		s = s.slice(0, 40).trim();
	return s;
}

/* A DNS line is used by the DNS switch, which hands it to dnsmasq, so what
 * reaches it has to be a bare address. A name or a prefix is dropped with a
 * note rather than passed on, where it would fail silently at query time. */
function checkDns(result) {
	var kept = [];
	(result.dns || []).forEach(function (d) {
		if (dests.isAddress(d))
			kept.push(d);
		else
			result.warnings.push({ message:
				_('"%s" is not an IP address, so it cannot be used as the DNS server.').format(d) });
	});
	result.dns = kept;
}

function parseConf(text) {
	var result = {
		source: 'conf',
		label: '',
		private_key: '', addresses: [], mtu: '', dns: [],
		peer: { public_key: '', preshared_key: '', endpoint_host: '',
			endpoint_port: '', allowed_ips: [], persistent_keepalive: '' },
		awg: {},
		errors: [],
		warnings: []
	};
	var section = null;
	var addressSeen = false, endpointSeen = false;
	var lines = String(text || '').split(/\r?\n/);

	for (var i = 0; i < lines.length; i++) {
		var lineNo = i + 1;
		var line = lines[i].replace(/#.*$/, '').trim();
		if (line.length === 0)
			continue;

		var m = line.match(/^\[(\w+)\]$/);
		if (m) {
			section = m[1].toLowerCase();
			if (section !== 'interface' && section !== 'peer')
				result.warnings.push({ line: lineNo,
					message: _('Section [%s] is ignored; only [Interface] and [Peer] are used.')
						.format(m[1]) });
			continue;
		}

		m = line.match(/^([A-Za-z][A-Za-z0-9_]*)\s*=\s*(.*)$/);
		if (!m) {
			result.errors.push({ line: lineNo,
				message: _('Not "Key = value": %s').format(line) });
			continue;
		}

		var key = m[1].toLowerCase();
		var value = m[2].trim();

		if (section === 'interface') {
			switch (key) {
			case 'privatekey':
				result.private_key = value;
				bytesOfKey(value, lineNo, 'PrivateKey', result.errors);
				break;
			case 'address':
				addressSeen = true;
				splitList(value).forEach(function (a, idx) {
					var why = cidrProblem(a);
					if (why)
						result.errors.push({ line: lineNo,
							message: _('Address %d: %s').format(idx + 1, why) });
					else
						result.addresses.push(a);
				});
				break;
			case 'mtu':
				result.mtu = String(parseInt(value, 10) || '');
				break;
			case 'dns':
				result.dns = splitList(value);
				break;
			case 'jc': case 'jmin': case 'jmax':
			case 's1': case 's2': case 's3': case 's4':
			case 'h1': case 'h2': case 'h3': case 'h4':
			case 'i1': case 'i2': case 'i3': case 'i4': case 'i5':
			case 'contentpaddingaddition':
			case 'rekeyaftertime': case 'rekeytimeout':
			case 'rejectaftertime': case 'keepalivetimeout':
			case 'maxhandshakeattempts':
				result.awg[key] = value;
				break;
			case 'headerprotectionkey':
				result.awg.headerprotectionkey = value;
				bytesOfKey(value, lineNo, 'HeaderProtectionKey', result.errors);
				break;
			case 'randomtrailers':
			case 'disablecookies':
				result.awg[key] = /^(on|1|true|yes)$/i.test(value) ? '1' : '0';
				break;
			default:
				result.warnings.push({ line: lineNo,
					message: _('"%s" is not used by this router and is ignored.').format(m[1]) });
			}
		}
		else if (section === 'peer') {
			switch (key) {
			case 'publickey':
				result.peer.public_key = value;
				bytesOfKey(value, lineNo, 'PublicKey', result.errors);
				break;
			case 'presharedkey':
				if (value.length) {
					result.peer.preshared_key = value;
					bytesOfKey(value, lineNo, 'PresharedKey', result.errors);
				}
				break;
			case 'endpoint':
				endpointSeen = true;
				// Two shapes: [IPv6]:port and host-or-IPv4:port. A hostname is a
				// perfectly normal endpoint (most Amnezia servers use one), so the
				// un-bracketed form must accept letters and dots as well.
				var ep = value.match(/^\[([0-9A-Fa-f:]+)\]:(\d+)$/) ||
				         value.match(/^([0-9A-Za-z._-]+):(\d+)$/);
				if (ep) {
					result.peer.endpoint_host = ep[1];
					/* A port outside the range is not something netifd can
					 * use; the address is kept so the message can quote it,
					 * the port is left empty and the paste is held back. */
					if (+ep[2] < 1 || +ep[2] > 65535) {
						result.errors.push({ line: lineNo,
							message: _('The server address must be host:port, got "%s"').format(value) });
					}
					else {
						result.peer.endpoint_port = ep[2];
					}
				}
				else {
					result.errors.push({ line: lineNo,
						message: _('The server address must be host:port, got "%s"').format(value) });
				}
				break;
			case 'allowedips':
				result.peer.allowed_ips = result.peer.allowed_ips.concat(splitList(value));
				break;
			case 'persistentkeepalive':
				result.peer.persistent_keepalive = String(parseInt(value, 10) || '');
				break;
			default:
				result.warnings.push({ line: lineNo,
					message: _('"%s" is not used by this router and is ignored.').format(m[1]) });
			}
		}
		else {
			result.warnings.push({ line: lineNo,
				message: _('This line is outside a [Section] and is ignored.') });
		}
	}

	if (!result.private_key)
		result.errors.push({ message: _('The private key is missing ([Interface] PrivateKey).') });
	if (!result.peer.public_key)
		result.errors.push({ message: _('The server public key is missing ([Peer] PublicKey).') });
	if (!result.peer.endpoint_host && !endpointSeen)
		result.errors.push({ message: _('The server address is missing ([Peer] Endpoint).') });
	if (result.addresses.length === 0 && !addressSeen)
		result.warnings.push({ message:
			_('No address in [Interface] Address; the tunnel will come up without one.') });

	checkDns(result);

	return result;
}


function decodeVpnLink(text) {
	var body = text.trim().replace(/^vpn:\/\//, '');
	var b64 = body.replace(/-/g, '+').replace(/_/g, '/');
	while (b64.length % 4)
		b64 += '=';
	return JSON.parse(atob(b64));
}

/* One decoded link, or one container of it. The parser only ever handles one
 * connection; how many the paste carried is the caller's question, which is
 * what parseAll() below is for. */
function parseVpnJson(json) {
	var errors = [], warnings = [];
	var containers = json.containers || [];
	if (containers.length === 0)
		return { source: 'vpn', errors: [{ message:
			_('The link contains no connection.') }], warnings: [] };
	if (containers.length > 1)
		warnings.push({ message:
			_('The link contains %d connections; the first one is used.').format(containers.length) });

	var awg = containers[0].awg || {};
	var inner = null;
	try { inner = JSON.parse(awg.last_config || 'null'); } catch (e) { inner = null; }

	// The nested conf text is the authoritative copy when it exists: it is what
	// the AmneziaVPN client writes to disk, and it repeats the keys and the
	// obfuscation parameters once more. The JSON around it has been seen with a
	// corrupted copy of the server key (33 bytes instead of 32), so the conf wins
	// and a disagreement is reported instead of silently accepted.
	var result;
	if (inner && typeof inner.config === 'string' && inner.config.indexOf('[Interface]') >= 0) {
		result = parseConf(inner.config);
		result.source = 'vpn';

		if (!result.peer.endpoint_host) {
			result.peer.endpoint_host = inner.hostName || json.hostName || '';
			result.peer.endpoint_port = String(inner.port || containers[0].port || '');
		}
		if (inner.server_pub_key && inner.server_pub_key !== result.peer.public_key)
			warnings.push({ message:
				_('The link carries two different server keys; the one from the embedded configuration is used.') });
		if (inner.client_priv_key && inner.client_priv_key !== result.private_key)
			warnings.push({ message:
				_('The link carries two different private keys; the one from the embedded configuration is used.') });
	}
	else {
		// No embedded conf: build the same shape from the JSON fields alone.
		result = {
			source: 'vpn',
			private_key: awg.client_priv_key || '',
			addresses: splitList(awg.client_ip),
			mtu: String(awg.mtu || ''),
			dns: splitList(json.dns1),
			peer: {
				public_key: awg.server_pub_key || '',
				preshared_key: awg.psk_key || '',
				endpoint_host: json.hostName || awg.hostName || '',
				endpoint_port: String(containers[0].port || ''),
				allowed_ips: [],
				persistent_keepalive: String(awg.persistent_keep_alive || '')
			},
			awg: {
				jc: awg.Jc, jmin: awg.Jmin, jmax: awg.Jmax,
				s1: awg.S1, s2: awg.S2, s3: awg.S3, s4: awg.S4,
				h1: awg.H1, h2: awg.H2, h3: awg.H3, h4: awg.H4,
				i1: awg.I1, i2: awg.I2, i3: awg.I3, i4: awg.I4, i5: awg.I5,
				headerprotectionkey: awg.HeaderProtectionKey || '',
				randomtrailers: /^on$/i.test(awg.RandomTrailers || '') ? '1' : '0',
				disablecookies: /^on$/i.test(awg.DisableCookies || '') ? '1' : '0'
			},
			errors: errors,
			warnings: warnings
		};
		bytesOfKey(result.private_key, 0, 'PrivateKey', errors);
		bytesOfKey(result.peer.public_key, 0, 'PublicKey', errors);
		if (!result.private_key)
			errors.push({ message: _('The connection has no private key.') });
		if (!result.peer.public_key)
			errors.push({ message: _('The connection has no server public key.') });
		if (!result.peer.endpoint_host)
			errors.push({ message: _('The connection has no server address.') });
	}

	/* The display name the client shows: "Amsterdam" instead of awg0, without
	 * renaming anything pbr or the watchdog point at. Absent in plain .conf
	 * pastes, which is why the field is not required anywhere. */
	result.label = cleanLabel(json.description ||
		(containers[0] && containers[0].description) || '');

	// AllowedIPs from the JSON are only used when the conf did not carry any.
	if (result.peer.allowed_ips.length === 0) {
		var allowed = awg.allowed_ips || containers[0].allowed_ips || [];
		if (Array.isArray(allowed))
			result.peer.allowed_ips = allowed.slice();
	}
	// The embedded-conf path already checked its DNS line; the JSON-only path
	// carries the same input and is held to the same rule.
	checkDns(result);
	/* A port that came from the link's JSON never went through the conf parser;
	 * the same range applies. */
	if (result.peer.endpoint_port !== '' &&
		(+result.peer.endpoint_port < 1 || +result.peer.endpoint_port > 65535))
		result.errors.push({ message: _('The server address must be host:port, got "%s"')
			.format(result.peer.endpoint_host + ':' + result.peer.endpoint_port) });
	// The JSON-only result was built around this array, so its warnings are
	// already in place; concatenating again would list every one of them twice.
	if (result.warnings !== warnings)
		result.warnings = (result.warnings || []).concat(warnings);
	return result;
}

function parseVpnLink(text) {
	var json;
	try {
		json = decodeVpnLink(text);
	} catch (e) {
		return { source: 'vpn', errors: [{ message:
			_('This does not decode as a vpn:// link (bad Base64 or JSON). Copy the whole link, including the part after the last "=".') }],
			warnings: [] };
	}
	return parseVpnJson(json);
}

/* Every connection a paste carries. AmneziaVPN's backup link can hold a dozen
 * servers, and "the first one is used" throws away the rest of what the user
 * just pasted. Each container goes through the same parser the single-link
 * path uses, so the embedded conf, the JSON fallback and every check stay in
 * one place. */
function parseAll(text) {
	var t = String(text || '').trim();
	if (!/^vpn:\/\//i.test(t))
		return [ parseAny(t) ];

	var json;
	try {
		json = decodeVpnLink(t);
	} catch (e) {
		return [ parseVpnLink(t) ];
	}

	var containers = json.containers || [];
	if (containers.length <= 1)
		return [ parseVpnJson(json) ];

	var results = containers.map(function (c) {
		return parseVpnJson({
			description: json.description,
			hostName: json.hostName,
			dns1: json.dns1,
			containers: [ c ]
		});
	});

	/* Two servers with the same name are two rows a user cannot tell apart;
	 * the endpoint is the only thing that differs. */
	var seen = {};
	results.forEach(function (r) {
		if (!r.label)
			return;
		if (seen[r.label])
			r.label = cleanLabel(r.label + ' · ' + (r.peer.endpoint_host || ''));
		seen[r.label] = true;
	});
	return results;
}

function parseAny(text) {
	var t = String(text || '').trim();
	if (t.length === 0)
		return { errors: [{ message: _('Nothing was pasted.') }], warnings: [] };
	if (/^vpn:\/\//i.test(t))
		return parseVpnLink(t);
	if (t.indexOf('[Interface]') >= 0 || /^\[Peer\]/im.test(t))
		return parseConf(t);
	return {
		errors: [{ message:
			_('This is neither a vpn:// link nor an AmneziaWG configuration ([Interface] ... [Peer] ...).') }],
		warnings: []
	};
}

return baseclass.extend({
	parseAny: parseAny,
	parseAll: parseAll,
	parseVpnLink: parseVpnLink,
	parseConf: parseConf
});
