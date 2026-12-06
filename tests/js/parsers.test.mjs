import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

/*
 * These two modules are LuCI modules: they end with `return baseclass.extend()`
 * and declare their dependencies with `'require x as y';` directives that LuCI's
 * loader turns into variables. Neither is valid JavaScript on its own, so this
 * harness does what the loader does - drop the directives, hand the dependencies
 * in as parameters - and then exercises the parsers the page actually uses.
 *
 * Run with: node --test tests/js/
 */

const here = dirname(fileURLToPath(import.meta.url));
const resources = join(here, '..', '..', 'luci-app-awg-split',
	'htdocs', 'luci-static', 'resources');
const modulePath = name => join(resources, 'awg-split', name);

/* LuCI's _() returns a string with .format(); the page relies on both. */
function translate(s) {
	const out = new String(s);
	out.format = (...args) => {
		let i = 0;
		return String(s).replace(/%[sd]/g, () => String(args[i++]));
	};
	return out;
}

globalThis.window = { _: translate };

function load(file, extra = {}) {
	const source = readFileSync(file, 'utf8')
		.replace(/^\s*'require [^']*';\s*$/gm, '');
	const names = Object.keys(extra);
	const factory = new Function('baseclass', ...names, source);
	return factory({ extend: o => o }, ...names.map(n => extra[n]));
}

const dests = load(modulePath('dests.js'));
const awgimport = load(modulePath('import.js'), { dests });

test('dests: addresses become prefixes', () => {
	const r = dests.parseList('1.2.3.4\n2001:db8::1');
	assert.deepEqual(r.v4, ['1.2.3.4/32']);
	assert.deepEqual(r.v6, ['2001:db8::1/128']);
	assert.equal(r.errors.length, 0);
});

test('dests: comments, commas and duplicates are handled', () => {
	const r = dests.parseList('1.2.3.0/24, 5.6.7.0/24 # office\n\n1.2.3.0/24\n');
	assert.deepEqual(r.v4, ['1.2.3.0/24', '5.6.7.0/24']);
	assert.equal(r.errors.length, 0);
});

test('dests: a bad line is reported with its number and the rest is kept', () => {
	const r = dests.parseList('1.2.3.0/24\nnot-an-address\n5.6.7.0/24');
	assert.deepEqual(r.v4, ['1.2.3.0/24', '5.6.7.0/24']);
	assert.equal(r.errors.length, 1);
	assert.equal(r.errors[0].line, 2);
	assert.match(String(r.errors[0].message), /not an IP address or network/);
});

test('dests: a domain is refused with advice, not silently dropped', () => {
	const r = dests.parseList('example.com');
	assert.equal(r.v4.length, 0);
	assert.equal(r.errors.length, 1);
	assert.match(String(r.errors[0].message), /Resolve it and paste the address/);
});

test('dests: domains are reported separately as well as refused', () => {
	/* The page offers to look a name up; that needs the list of names, not
	 * only the error message that describes them. */
	const r = dests.parseList('1.2.3.0/24\nexample.com\nshop.example.org # comment');
	assert.deepEqual(r.domains, [ 'example.com', 'shop.example.org' ]);
	assert.equal(r.errors.length, 2);
	assert.deepEqual(r.v4, [ '1.2.3.0/24' ]);
	assert.deepEqual(dests.parseList('1.2.3.4').domains, []);
});

test('dests: out-of-range prefixes are reported', () => {
	assert.equal(dests.parseList('1.2.3.0/33').errors.length, 1);
	assert.equal(dests.parseList('2001:db8::/129').errors.length, 1);
	assert.equal(dests.parseList('1.2.3.0/24').errors.length, 0);
});

test('dests: a private destination warns but is still routed', () => {
	const r = dests.parseList('192.168.0.0/16');
	assert.deepEqual(r.v4, ['192.168.0.0/16']);
	assert.equal(r.errors.length, 0);
	assert.equal(r.warnings.length, 1);
});

test('dests: isAddress accepts a bare address only', () => {
	assert.equal(dests.isAddress('1.2.3.4'), true);
	assert.equal(dests.isAddress('2001:db8::1'), true);
	assert.equal(dests.isAddress('1.2.3.4/32'), false);
	assert.equal(dests.isAddress('example.com'), false);
	assert.equal(dests.isAddress(''), false);
});


test('dests: isNetwork is strict about the address and the prefix', () => {
	assert.equal(dests.isNetwork('10.0.0.2/32'), true);
	assert.equal(dests.isNetwork('10.0.0.2'), true);
	assert.equal(dests.isNetwork('2001:db8::1/64'), true);
	assert.equal(dests.isNetwork('1.2.3.4.5'), false);
	assert.equal(dests.isNetwork('999.1.1.1'), false);
	assert.equal(dests.isNetwork('::::::::'), false);
	assert.equal(dests.isNetwork('10.0.0.1/33'), false);
	assert.equal(dests.isNetwork('2001:db8::/129'), false);
	assert.equal(dests.isNetwork('10.0.0.1/24/8'), false);
	assert.equal(dests.isNetwork(''), false);
});


const CONF = [
	'[Interface]',
	'PrivateKey = yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk=',
	'Address = 10.8.0.2/32',
	'DNS = 10.8.0.1',
	'MTU = 1420',
	'',
	'[Peer]',
	'PublicKey = xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg=',
	'AllowedIPs = 0.0.0.0/0, ::/0',
	'Endpoint = vpn.example.com:51820',
	'PersistentKeepalive = 25'
].join('\n');

test('import: a complete configuration parses', () => {
	const r = awgimport.parseConf(CONF);
	assert.equal(r.source, 'conf');
	assert.deepEqual(r.errors, []);
	assert.equal(r.private_key, 'yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk=');
	assert.deepEqual(r.addresses, ['10.8.0.2/32']);
	assert.deepEqual(r.dns, ['10.8.0.1']);
	assert.equal(r.mtu, '1420');
	assert.equal(r.peer.public_key, 'xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg=');
	assert.equal(r.peer.endpoint_host, 'vpn.example.com');
	assert.equal(r.peer.endpoint_port, '51820');
	assert.deepEqual(r.peer.allowed_ips, ['0.0.0.0/0', '::/0']);
	assert.equal(r.peer.persistent_keepalive, '25');
});

test('import: a DNS line that is not an address is dropped with a note', () => {
	const r = awgimport.parseConf(CONF.replace('DNS = 10.8.0.1', 'DNS = dns.example.com'));
	assert.deepEqual(r.dns, []);
	assert.equal(r.errors.length, 0);
	assert.equal(r.warnings.length, 1);
	assert.match(String(r.warnings[0].message), /cannot be used as the DNS server/);
});

test('import: a line that is not key = value is reported with its number', () => {
	const r = awgimport.parseConf(CONF.replace('MTU = 1420', 'just some text'));
	assert.equal(r.errors.length, 1);
	assert.equal(r.errors[0].line, 5);
	assert.equal(r.private_key, 'yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk=');
});

test('import: a short key is rejected', () => {
	const r = awgimport.parseConf(CONF.replace(
		'yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk=', 'dG9vc2hvcnQ='));
	assert.equal(r.errors.length, 1);
	assert.match(String(r.errors[0].message), /PrivateKey/);
});

test('import: an unknown section is ignored, not fatal', () => {
	const r = awgimport.parseConf('[Extra]\nSomething = 1\n' + CONF);
	assert.deepEqual(r.errors, []);
	assert.ok(r.warnings.some(w => /\[Extra\]/.test(String(w.message))));
});

test('import: an address that only looks like one is refused', () => {
	/* Each of these used to be accepted, written to uci, and then rejected by
	 * the proto handler - a tunnel that exists and forwards nothing. */
	for (const bad of [ '1.2.3.4.5', '999.1.1.1', '::::::::', '10.0.0.1/33', '10.0.0.1/x' ]) {
		const r = awgimport.parseConf(CONF.replace('Address = 10.8.0.2/32',
			'Address = ' + bad));
		assert.deepEqual(r.addresses, [], bad);
		assert.ok(r.errors.length > 0, bad);
		assert.match(String(r.errors[0].message), /Address 1: /, bad);
	}
});

test('import: a port outside 1-65535 is refused before it reaches uci', () => {
	for (const bad of [ 'vpn.example.com:0', 'vpn.example.com:65536', 'vpn.example.com:999999' ]) {
		const r = awgimport.parseConf(CONF.replace('Endpoint = vpn.example.com:51820',
			'Endpoint = ' + bad));
		assert.equal(r.peer.endpoint_port, '', bad);
		assert.equal(r.errors.length, 1, bad);
		assert.match(String(r.errors[0].message), /host:port/, bad);
	}
	const ok = awgimport.parseConf(CONF.replace('Endpoint = vpn.example.com:51820',
		'Endpoint = vpn.example.com:65535'));
	assert.deepEqual(ok.errors, []);
	assert.equal(ok.peer.endpoint_port, '65535');
});

test('import: a port from the link JSON is held to the same range', () => {
	const json = { containers: [ {
		awg: {
			client_priv_key: 'yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk=',
			server_pub_key: 'xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg=',
			client_ip: '10.8.0.2/32',
			hostName: 'vpn.example.com'
		},
		port: 70000
	} ] };
	const link = 'vpn://' + Buffer.from(JSON.stringify(json), 'utf8')
		.toString('base64url');
	const r = awgimport.parseAny(link);
	assert.equal(r.errors.length, 1);
	assert.match(String(r.errors[0].message), /host:port/);
});

test('import: a link with several servers yields one result per server', () => {
	const mkc = (host, desc) => {
		const c = { port: 51820,
			awg: { last_config: JSON.stringify({ config: CONF.replace('vpn.example.com', host) }) } };
		if (desc) c.description = desc;
		return c;
	};
	const json = { description: 'Home',
		containers: [ mkc('a.example'), mkc('b.example'), mkc('c.example') ] };
	const link = 'vpn://' + Buffer.from(JSON.stringify(json), 'utf8').toString('base64url');
	const results = awgimport.parseAll(link);
	assert.equal(results.length, 3);
	assert.deepEqual(results.map(r => r.peer.endpoint_host),
		[ 'a.example', 'b.example', 'c.example' ]);
	assert.ok(results.every(r => r.errors.length === 0));
	/* Same name on every server is a row a user cannot tell apart. */
	assert.equal(results[0].label, 'Home');
	assert.equal(results[1].label, 'Home · b.example');
});

test('import: parseAll passes one connection and a .conf straight through', () => {
	const one = { containers: [ { awg: { last_config: JSON.stringify({ config: CONF }) } } ] };
	const link = 'vpn://' + Buffer.from(JSON.stringify(one), 'utf8').toString('base64url');
	assert.equal(awgimport.parseAll(link).length, 1);
	assert.equal(awgimport.parseAll(CONF).length, 1);
	assert.equal(awgimport.parseAll(CONF)[0].source, 'conf');
	const empty = awgimport.parseAll('');
	assert.equal(empty.length, 1);
	assert.match(String(empty[0].errors[0].message), /Nothing was pasted/);
});

test('import: parseAny still says when it only used the first connection', () => {
	const mkc = host => ({ awg: { last_config: JSON.stringify({ config: CONF }) },
		port: 51820, description: host });
	const json = { containers: [ mkc('a'), mkc('b') ] };
	const link = 'vpn://' + Buffer.from(JSON.stringify(json), 'utf8').toString('base64url');
	const r = awgimport.parseAny(link);
	assert.equal(r.peer.endpoint_host, 'vpn.example.com');
	assert.ok(r.warnings.some(w => /2 connections/.test(String(w.message))));
});

test('import: parseAny routes each input to the right parser', () => {
	assert.equal(awgimport.parseAny(CONF).source, 'conf');
	assert.match(String(awgimport.parseAny('').errors[0].message), /Nothing was pasted/);
	assert.match(String(awgimport.parseAny('hello').errors[0].message),
		/neither a vpn:\/\/ link nor an AmneziaWG configuration/);
	const bad = awgimport.parseAny('vpn://not-base64!!');
	assert.equal(bad.source, 'vpn');
	assert.match(String(bad.errors[0].message), /does not decode as a vpn:\/\/ link/);
});

test('import: a vpn:// link with an embedded configuration uses it', () => {
	const inner = { config: CONF, hostName: 'ignored.example.com' };
	const json = { containers: [ { awg: { last_config: JSON.stringify(inner) } } ] };
	const link = 'vpn://' + Buffer.from(JSON.stringify(json), 'utf8')
		.toString('base64url');
	const r = awgimport.parseAny(link);
	assert.equal(r.source, 'vpn');
	assert.equal(r.peer.endpoint_host, 'vpn.example.com');
	assert.deepEqual(r.errors, []);
});

/* The client names its servers; that name is the only part of a paste that
 * tells two of them apart on the page, so it is carried as the display name.
 * A label that is not one line, or longer than the rename field allows, is
 * trimmed here rather than rejected - it is decoration, not configuration. */
test('import: the client\'s name for the server becomes the display name', () => {
	const json = {
		description: '  Amsterdam\tNL  ',
		containers: [ { awg: { last_config: JSON.stringify({ config: CONF }) } } ]
	};
	const link = 'vpn://' + Buffer.from(JSON.stringify(json), 'utf8')
		.toString('base64url');
	assert.equal(awgimport.parseAny(link).label, 'Amsterdam NL');
});

test('import: a container name is used when the link has none of its own', () => {
	const json = { containers: [ {
		description: 'Home',
		awg: { last_config: JSON.stringify({ config: CONF }) }
	} ] };
	const link = 'vpn://' + Buffer.from(JSON.stringify(json), 'utf8')
		.toString('base64url');
	assert.equal(awgimport.parseAny(link).label, 'Home');
});

test('import: no name in the paste means no display name is set', () => {
	assert.equal(awgimport.parseConf(CONF).label, '');
	const json = { containers: [ { awg: { last_config: JSON.stringify({ config: CONF }) } } ] };
	const link = 'vpn://' + Buffer.from(JSON.stringify(json), 'utf8')
		.toString('base64url');
	assert.equal(awgimport.parseAny(link).label, '');
});

test('import: an over-long name is cut to something the page can hold', () => {
	const json = {
		description: 'x'.repeat(80),
		containers: [ { awg: { last_config: JSON.stringify({ config: CONF }) } } ]
	};
	const link = 'vpn://' + Buffer.from(JSON.stringify(json), 'utf8')
		.toString('base64url');
	assert.equal(awgimport.parseAny(link).label.length, 40);
});
