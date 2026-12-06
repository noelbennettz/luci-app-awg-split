'use strict';
'require baseclass';

/*
 * Parse a pasted list of destinations into the two groups pbr understands: IPv4
 * prefixes and IPv6 prefixes.
 *
 * Addresses only: this firmware routes by destination address, so a name in the
 * list is reported as an error with a hint to resolve it, rather than silently
 * doing nothing at routing time.
 *
 * The pasted text is the whole interface - users copy a column out of a text
 * file, a spreadsheet or a browser, so it arrives with comments, blank lines,
 * commas and mixed address families. Everything readable is accepted, everything
 * else is reported with its line number and kept visible; a paste never fails as
 * a whole.
 */

var _ = (typeof window !== 'undefined' && typeof window._ === 'function')
	? window._ : function (s) { return s; };

var PRIVATE = [
	[ '10.0.0.0', 8 ], [ '172.16.0.0', 12 ], [ '192.168.0.0', 16 ],
	[ '127.0.0.0', 8 ], [ '169.254.0.0', 16 ], [ '100.64.0.0', 10 ]
];

function toInt(ip) {
	var p = ip.split('.');
	return ((+p[0] << 24) >>> 0) + (+p[1] << 16) + (+p[2] << 8) + (+p[3]);
}

function isPrivate(ip) {
	for (var i = 0; i < PRIVATE.length; i++) {
		var base = PRIVATE[i][0], bits = PRIVATE[i][1];
		var mask = bits === 0 ? 0 : (0xFFFFFFFF << (32 - bits)) >>> 0;
		if ((toInt(ip) & mask) === (toInt(base) & mask))
			return true;
	}
	return false;
}

function ipv4Ok(a) {
	var p = a.split('.');
	if (p.length !== 4)
		return false;
	for (var i = 0; i < 4; i++)
		if (!/^\d{1,3}$/.test(p[i]) || +p[i] > 255)
			return false;
	return true;
}

function ipv6Ok(a) {
	if (!/^[0-9A-Fa-f:]+$/.test(a) || a.indexOf(':::') >= 0)
		return false;
	var valid = function (g) { return /^[0-9A-Fa-f]{1,4}$/.test(g); };
	if (a.indexOf('::') >= 0) {
		var halves = a.split('::');
		if (halves.length > 2)
			return false;
		var groups = (halves[0] ? halves[0].split(':') : [])
			.concat(halves[1] ? halves[1].split(':') : []);
		return groups.length <= 7 && groups.every(valid);
	}
	var all = a.split(':');
	return all.length === 8 && all.every(valid);
}

/* Only used to word the error better: "a domain, which this router does not
 * route by" is more useful than "not an address". */
function domainLike(tok) {
	var bare = tok.replace(/^\*\./, '');
	if (bare.indexOf('.') < 0)
		return false;
	return bare.split('.').every(function (label) {
		return /^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$/.test(label);
	});
}

function splitPrefix(tok) {
	var i = tok.lastIndexOf('/');
	if (i < 0)
		return { addr: tok, len: null };
	return { addr: tok.slice(0, i), len: tok.slice(i + 1) };
}

function classify(tok, lineNo, out) {
	var sp = splitPrefix(tok);
	var v6 = sp.addr.indexOf(':') >= 0;

	if (v6) {
		if (!ipv6Ok(sp.addr)) {
			out.errors.push({ line: lineNo, text: tok,
				message: _('"$" is not a valid IPv6 address').replace('$', tok) });
			return;
		}
		if (sp.len !== null && (!/^\d{1,3}$/.test(sp.len) || +sp.len > 128)) {
			out.errors.push({ line: lineNo, text: tok,
				message: _('the prefix of $ can only be 0-128').replace('$', tok) });
			return;
		}
		out.v6.push(sp.len === null ? tok + '/128' : tok);
		return;
	}

	if (ipv4Ok(sp.addr)) {
		if (sp.len !== null && (!/^\d{1,2}$/.test(sp.len) || +sp.len > 32)) {
			out.errors.push({ line: lineNo, text: tok,
				message: _('the prefix of $ can only be 0-32').replace('$', tok) });
			return;
		}
		if (isPrivate(sp.addr))
			out.warnings.push({ line: lineNo,
				message: _('$ is a private address; traffic to it usually does not need the tunnel')
					.replace('$', tok) });
		out.v4.push(sp.len === null ? tok + '/32' : tok);
		return;
	}

	if (domainLike(tok)) {
		/* Kept aside as well as reported: the page can look these up on the
		 * WAN and replace them with addresses, which is the one thing a user
		 * who pasted a name actually wants. */
		out.domains.push(tok);
		out.errors.push({ line: lineNo, text: tok,
			message: _('"$" is a domain name; this router splits by address only. Resolve it and paste the address instead.').replace('$', tok) });
		return;
	}

	out.errors.push({ line: lineNo, text: tok,
		message: _('"$" is not an IP address or network').replace('$', tok) });
}

function parseList(text) {
	var out = { v4: [], v6: [], domains: [], errors: [], warnings: [] };
	var seen = {};
	var lines = String(text || '').split(/\r?\n/);

	for (var i = 0; i < lines.length; i++) {
		var line = lines[i].replace(/#.*$/, '').trim();
		if (line.length === 0)
			continue;
		var tokens = line.split(/[,\s]+/);
		for (var j = 0; j < tokens.length; j++) {
			var tok = tokens[j];
			if (tok.length === 0 || seen[tok])
				continue;
			seen[tok] = true;
			classify(tok, i + 1, out);
		}
	}
	return out;
}

/* A single address with no prefix: what may be handed to a resolver. Kept here
 * because the same parser decides what a split entry is, and a DNS server that
 * this module would reject must not reach dnsmasq. */
function isAddress(tok) {
	var t = String(tok || '');
	if (t.length === 0 || t.indexOf('/') >= 0)
		return false;
	return t.indexOf(':') >= 0 ? ipv6Ok(t) : ipv4Ok(t);
}

/* A single address with an optional prefix: what an [Interface] Address line may
 * hold. Strict on purpose - this value becomes the tunnel's own address, and a
 * typo that uci accepts but netifd cannot use is a tunnel that comes up and
 * forwards nothing, which the page would report as "connected". */
function isNetwork(tok) {
	var sp = splitPrefix(String(tok || ''));
	if (sp.addr.length === 0)
		return false;
	var v6 = sp.addr.indexOf(':') >= 0;
	if (v6 ? !ipv6Ok(sp.addr) : !ipv4Ok(sp.addr))
		return false;
	if (sp.len === null)
		return true;
	if (!/^\d{1,3}$/.test(sp.len))
		return false;
	return +sp.len <= (v6 ? 128 : 32);
}

function summary(r) {
	var parts = [];
	if (r.v4.length) parts.push(_('%d IPv4').replace('%d', r.v4.length));
	if (r.v6.length) parts.push(_('%d IPv6').replace('%d', r.v6.length));
	return parts.join(' · ');
}

return baseclass.extend({
	parseList: parseList,
	summary: summary,
	isAddress: isAddress,
	isNetwork: isNetwork
});
