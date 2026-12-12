'use strict';
'require view';
'require uci';
'require fs';
'require ui';
'require poll';
'require rpc';
'require awg-split.import as awgimport';
'require awg-split.dests as dests';

/*
 * The one page this firmware ships for AmneziaWG.
 *
 * Design rules that shape the code below (see the design note, section 4.9):
 *   - pasting a link and pressing Add must bring the tunnel up; no second page
 *   - no internal vocabulary on screen: no proto, handshake, CIDR, nftset
 *   - every error names the line and says what to do next
 *   - the advanced parameters stay one fold away, never in the way
 */

var callDump = rpc.declare({ object: 'network.interface', method: 'dump' });

/* Inline because this is one page and a stylesheet package would be a second
 * thing to install.
 *
 * Layout only. Colours, fonts and radii come from the theme - bootstrap (light
 * and dark) defines --success-color-high, --border-color-low, --font-mono and
 * friends - with a neutral fallback for themes that do not. A page that brings
 * its own palette looks wrong in every theme except the one it was written
 * against, and this page is meant to be dropped into any of them. */
var STYLE = [
	/* Three blocks - connections, split routing, failover - each a card. Only
	 * spacing, borders and radii are set; every colour comes from the theme so
	 * the page keeps looking native in bootstrap, material and 2020. */
	'.awg-card{padding:14px 16px;margin:0 0 18px;border:1px solid var(--border-color-low,rgba(128,128,128,.22));border-radius:var(--border-radius,10px);box-shadow:0 1px 2px rgba(0,0,0,.05)}',
	'.awg-card>h3{margin:0 0 10px;font-size:1.12em;line-height:1.3}',
	'.awg-card>.cbi-map-descr{margin:-4px 0 10px;opacity:.8}',
	'.awg-subhead{margin:18px 0 8px;padding-top:14px;border-top:1px solid var(--border-color-low,rgba(128,128,128,.22));font-weight:bold}',
	'.awg-row{padding:12px 0;border-bottom:1px solid var(--border-color-low,rgba(128,128,128,.25))}',
	'.awg-row:first-child{padding-top:2px}',
	'.awg-row:last-child{padding-bottom:2px;border-bottom:0}',
	'.awg-row-head{display:flex;align-items:center;gap:8px;flex-wrap:wrap}',
	'.awg-dot{font-size:15px;line-height:1}',
	'.awg-dot-up{color:var(--success-color-high,#2e7d32)}',
	'.awg-dot-wait{color:var(--warn-color-high,#ef6c00)}',
	'.awg-dot-down{color:var(--error-color-high,#c62828)}',
	'.awg-state{flex:1;min-width:12em}',
	'.awg-traffic{opacity:.6;font-variant-numeric:tabular-nums;font-size:.9em}',
	'.awg-row-actions{margin-top:8px;display:flex;gap:6px;flex-wrap:wrap}',
	'.awg-paste{width:100%;box-sizing:border-box;min-height:0;font-family:var(--font-mono,monospace);font-size:.9em}',
	'.awg-paste-wrap{margin-top:14px}',
	'.awg-paste-actions{margin-top:6px}',
	/* The drop target is the whole paste block, not just the textarea: a file
	 * dragged from a folder usually lands a centimetre off. */
	'.awg-drop{outline:2px dashed var(--border-color-low,rgba(128,128,128,.5));outline-offset:4px;border-radius:8px}',
	'.awg-pick{margin:6px 0;flex-wrap:wrap}',
	'.awg-modes{display:flex;gap:16px;flex-wrap:wrap;margin:8px 0}',
	'.awg-mode{display:flex;align-items:center;gap:6px;cursor:pointer}',
	'.awg-summary{display:flex;align-items:center;gap:10px;flex-wrap:wrap;margin-top:6px}',
	'.awg-summary-text,.awg-setcount,.awg-route-note,.awg-via-label{opacity:.75;font-size:.9em}',
	'.awg-setcount{margin-top:6px}',
	'.awg-route-note{margin-top:4px}',
	'.awg-via-label{margin-top:10px}',
	'.awg-via{margin:4px 0}',
	'.awg-via-row{display:flex;align-items:center;gap:8px;margin:6px 0;padding:6px 10px;border:1px solid var(--border-color-low,rgba(128,128,128,.22));border-radius:8px}',
	'.awg-via-index{opacity:.55;min-width:1.6em}',
	'.awg-via-btn{padding:2px 8px;line-height:1}',
	'.awg-failopen{margin-top:10px}',
	'.awg-banner{padding:8px 12px;margin:0 0 12px;border-left:3px solid var(--warn-color-high,#ef6c00);font-size:.92em}',
	'.awg-note{padding:8px 12px;border-left:3px solid var(--border-color-low,rgba(128,128,128,.4));font-size:.92em}',
	'.awg-error{color:var(--error-color-high,#c62828);margin-top:4px}',
	'.awg-warning{color:var(--warn-color-high,#ef6c00);margin-top:4px}',
	'.awg-ok{color:var(--success-color-high,#2e7d32);margin-top:4px}',
	'.awg-details{margin-top:8px;padding-top:8px;border-top:1px solid var(--border-color-low,rgba(128,128,128,.25))}',
	'.awg-advanced{margin-top:10px;padding-top:10px;border-top:1px solid var(--border-color-low,rgba(128,128,128,.25))}',
	'.awg-danger{margin-top:14px;padding-top:12px;border-top:1px solid var(--border-color-low,rgba(128,128,128,.25))}',
	'.awg-danger-note{margin-top:6px;opacity:.75;font-size:.9em}',
	'.awg-empty{padding:16px 0 8px;text-align:center}',
	'.awg-empty h4{margin:0 0 6px;font-size:1.05em}',
	'.awg-empty p{opacity:.75;margin:0}',
	'.awg-advanced .cbi-button+.cbi-button{margin-left:6px}',
	'.awg-rename{display:flex;gap:8px;align-items:center;flex-wrap:wrap;margin-top:10px}',
	'.awg-rename input{flex:1 1 12em;min-width:8em}',
	'.awg-ifname,.awg-server{opacity:.6;font-size:.85em}',
	'.awg-saved{margin-left:8px}',
	'.awg-auto{margin-top:12px}',
	'.awg-detail-row{display:flex;gap:8px;margin:2px 0;flex-wrap:wrap}',
	'.awg-detail-label{opacity:.7;min-width:8em}',
	'.awg-diag-heading{font-weight:bold;font-size:1.1em;margin:0 0 6px}',
	'.awg-diag-raw{white-space:pre-wrap;font-size:.85em;max-height:40vh;overflow:auto}',
	'@media(max-width:480px){.awg-card{padding:10px 12px}.awg-row-actions .cbi-button{flex:1 1 45%}}',
	'@media(max-width:600px){.awg-row-actions .cbi-button{min-height:44px}.awg-via-btn{min-width:44px;min-height:44px;padding:0}}'
].join('');


function awgIfaces() {
	return uci.sections('network', 'interface').filter(function (s) {
		return s.proto === 'amneziawg';
	});
}

function peerSectionOf(name) {
	var s = uci.sections('network', 'amneziawg_' + name);
	return s.length ? s[0] : null;
}

function labelOf(name) {
	var s = uci.sections('network', 'interface').filter(function (x) {
		return x['.name'] === name;
	})[0];
	return s && s.description ? s.description : '';
}

/* A UCI list option comes back as an array for two or more values and as a
 * plain string for one; every consumer needs the same shape. */
function listOf(v) {
	if (v === undefined || v === null || v === '')
		return [];
	return Array.isArray(v) ? v : [ v ];
}

/* status.sh answers with "awg0=41 awg1=23" for the per-connection numbers -
 * the shell has no JSON writer - so a single value is either there or not. */
function mapOf(v) {
	var out = {};
	String(v === undefined || v === null ? '' : v).split(/\s+/).forEach(function (kv) {
		var i = kv.indexOf('=');
		if (i > 0)
			out[kv.substring(0, i)] = kv.substring(i + 1);
	});
	return out;
}

/* netifd's default for 'auto' is yes, so a missing option means "on" - an older
 * tunnel, created before the page wrote the option, keeps starting at boot. */
function autoOn(iface) {
	return !iface || iface.auto !== '0';
}

/* Rows and the DNS note show the display name; the failover sentences have to
 * say the same thing, or "Currently using awg0" reads as a different connection
 * from the "Work" two lines above it. */
function labelList(names) {
	return names.map(function (n) { return labelOf(n) || n; }).join(', ');
}

function dumpOf(dump, name) {
	var list = (dump && dump.interface) || [];
	for (var i = 0; i < list.length; i++)
		if (list[i].interface === name)
			return list[i];
	return null;
}

function humanAge(seconds) {
	if (!isFinite(seconds) || seconds <= 0)
		return null;
	if (seconds < 90)
		return _('%d seconds ago').format(seconds);
	if (seconds < 5400)
		return _('%d minutes ago').format(Math.round(seconds / 60));
	if (seconds < 172800)
		return _('%d hours ago').format(Math.round(seconds / 3600));
	return _('%d days ago').format(Math.round(seconds / 86400));
}

function humanBytes(n) {
	n = parseInt(n, 10) || 0;
	if (n < 1024) return n + ' B';
	if (n < 1048576) return (n / 1024).toFixed(1) + ' KB';
	if (n < 1073741824) return (n / 1048576).toFixed(1) + ' MB';
	return (n / 1073741824).toFixed(2) + ' GB';
}

/* The same staleness rule the watchdog and the Failover note use: an old
 * handshake is not a working tunnel, however long the interface stays up. */
function staleLimit() {
	var interval = parseInt(uci.get('awgsplit', 'main', 'probe_interval'), 10) || 30;
	var limit = parseInt(uci.get('awgsplit', 'main', 'probe_stale'), 10) || 180;
	if (limit < interval * 3)
		limit = interval * 3;
	return limit;
}

function maskKey(k) {
	/* Never render part of a key: a screenshot of this page is exactly the kind
	 * of thing that ends up in a bug report. */
	return k ? '••••••••' : '';
}

function nextName() {
	var used = {};
	awgIfaces().forEach(function (s) { used[s['.name']] = true; });
	for (var i = 0; i < 100; i++)
		if (!used['awg' + i])
			return 'awg' + i;
	return 'awg0';
}

function tunnelFacts(name) {
	return Promise.all([
		fs.exec('/usr/bin/awg', [ 'show', name, 'latest-handshakes' ])
			.catch(function () { return { stdout: '' }; }),
		fs.exec('/usr/bin/awg', [ 'show', name, 'transfer' ])
			.catch(function () { return { stdout: '' }; })
	]).then(function (res) {
		var hs = 0, rx = 0, tx = 0;
		var cols = (res[0].stdout || '').trim().split(/\s+/);
		if (cols.length >= 2)
			hs = parseInt(cols[1], 10) || 0;
		var t = (res[1].stdout || '').trim().split(/\s+/);
		if (t.length >= 3) {
			rx = parseInt(t[1], 10) || 0;
			tx = parseInt(t[2], 10) || 0;
		}
		return { handshake: hs, rx: rx, tx: tx };
	});
}

return view.extend({
	// No page-level Save/Apply: every action on this page takes effect at once,
	// so a footer asking the user to "apply" would be a lie and one more button
	// to understand. LuCI renders that footer whenever any of these is a
	// function, and the base view defines them, so they are nulled out here.
	handleSaveApply: null,
	handleSave: null,
	handleReset: null,

	load: function () {
		return Promise.all([
			uci.load('network'),
			/* Not present until the first apply; a missing config is not an error. */
			uci.load('awgsplit').catch(function () {}),
			/* pbr holds the live egress; the watchdog rewrites it behind our back. */
			uci.load('pbr').catch(function () {}),
			callDump().catch(function () { return { interface: [] }; })
		]);
	},

	render: function (data) {
		var self = this;
		this.dump = data[1] || { interface: [] };
		this.facts = {};
		this.openDetails = {};
		var list = E('div', {}, []);
		var empty = E('div', { 'id': 'awg-empty', 'class': 'awg-empty' }, [
			E('h4', {}, [ _('No connection yet') ]),
			E('p', {}, [ _('Paste your vpn:// link below and press Add. Copy it from AmneziaVPN with "Share" - no other setting is needed.') ])
		]);
		var paste = this.renderPaste();
		var split = this.renderSplit();
		/* DNS is not a block of its own: what the resolver does is a direct
		 * consequence of the failover choice, so the switch sits inside that
		 * card and the page keeps three blocks: connections, split, failover. */
		var dns = this.renderDns();
		var failover = this.renderFailover(dns);

		/* The connection list and the paste box are one block: a tunnel is
		 * added, inspected and removed in the same place. */
		var connections = E('div', { 'class': 'cbi-section awg-card' }, [
			E('h3', {}, [ _('Connections') ]),
			empty,
			list,
			paste
		]);

		var root = E('div', { 'class': 'cbi-map' }, [
			E('style', {}, [ STYLE ]),
			E('h2', {}, [ _('AmneziaWG') ]),
			E('div', { 'class': 'cbi-map-descr' }, [
				_('One page for the connection, what goes through it, and what happens when it drops.')
			]),
			connections,
			split,
			failover
		]);

		this.tunnels = list;
		this.emptyBox = empty;
		this.refresh();

		poll.add(function () { return self.refresh(); }, 5);

		return root;
	},

	/* Rebuild the tunnel rows from UCI + live status. Called on load and every
	 * 5 seconds; the rows are cheap and rebuilding avoids stale state. */
	refresh: function (force) {
		var self = this;

		/* The rows are rebuilt every 5 seconds, which would replace whatever
		 * the user is interacting with inside an open Settings fold (the
		 * display-name field, the boot switch, the Remove button). While focus
		 * is anywhere in a fold, leave the rows alone; the next poll after the
		 * focus moves picks up the new values. A change that came from this
		 * page (a name was just saved) passes force, because there is nothing
		 * left to protect and the row has to show the new name. */
		var ae = document.activeElement;
		if (!force && ae && ae.closest && ae.closest('.awg-details'))
			return Promise.resolve();

		return callDump().catch(function () { return { interface: [] }; })
			.then(function (dump) {
				self.dump = dump;
				var ifaces = awgIfaces();
				self.emptyBox.style.display = ifaces.length ? 'none' : '';

				return Promise.all(ifaces.map(function (s) {
					return tunnelFacts(s['.name']).then(function (f) {
						self.facts[s['.name']] = f;
					});
				}));
			})
			.then(function () {
				var ifaces = awgIfaces();
				while (self.tunnels.firstChild)
					self.tunnels.removeChild(self.tunnels.firstChild);
				ifaces.forEach(function (s) {
					self.tunnels.appendChild(self.renderTunnel(s));
				});
				// The rows are rebuilt every 5 seconds, so an open Details panel
				// would silently collapse on its own. Remember which ones the user
				// opened and re-open them on the new nodes.
				ifaces.forEach(function (s) {
					if (self.openDetails[s['.name']])
						self.showDetails(s['.name'], true);
				});

				/* Rule count and the egress only change when the watchdog or an
				 * Apply rewrites them, so they are polled less often than the
				 * tunnel state. The pbr cache is dropped with them: the egress
				 * comes from pbr's own section, which the watchdog edits. */
				self.tick = (self.tick || 0) + 1;
				if (self.tick % 3 === 0) {
					self.refreshStatus();
					uci.unload('pbr');
					uci.load('pbr').catch(function () {}).then(function () {
						self.updateFailoverNote();
					});
				}
				else {
					self.updateFailoverNote();
				}
			});
	},

	renderTunnel: function (s) {
		var self = this;
		var name = s['.name'];
		var st = dumpOf(this.dump, name);
		var f = this.facts[name] || { handshake: 0, rx: 0, tx: 0 };
		var up = !!(st && st.up);
		var now = Math.floor(Date.now() / 1000);
		var age = f.handshake > 0 ? now - f.handshake : -1;

		var state, dotClass;
		var fresh = up && age >= 0 && age < staleLimit();
		var dead = String((this.status && this.status.dead) || '')
			.split(/\s+/).indexOf(name) >= 0;
		/* A tunnel this page switched off on purpose is not a broken one; the
		 * row says which it is, because it comes back at the next restart. */
		var manual = String((this.status && this.status.manual) || '')
			.split(/\s+/).indexOf(name) >= 0;
		if (!up) {
			dotClass = 'awg-dot-down';
			state = manual
				? _('Disconnected, and it starts again when the router restarts.')
				: _('Not connected');
		}
		else if (age < 0) {
			dotClass = 'awg-dot-wait';
			/* "Connecting…" for ten minutes is not information. After a minute
			 * without a handshake, say what is actually true. */
			state = (st && st.uptime > 60) ? _('No reply from the server yet') : _('Connecting…');
		}
		else if (!fresh) {
			/* The interface can stay up with an old handshake. The Failover
			 * section already calls that "not answered recently"; the row must
			 * not keep a green dot and "Connected" next to it. */
			dotClass = 'awg-dot-wait';
			state = _('No reply from the server recently') + ' · ' +
				_('last success %s').format(humanAge(age));
		}
		else if (dead) {
			/* The watchdog's probe failed: the handshake is fine but packets
			 * are not coming back. Reporting "Connected" here would be the
			 * same kind of half-truth as a policy that was never applied. */
			dotClass = 'awg-dot-wait';
			state = _('Connected, but nothing is getting through');
		}
		else {
			dotClass = 'awg-dot-up';
			state = _('Connected') + (age >= 0 ? ' · ' + _('last success %s').format(humanAge(age)) : '');
		}

		var peer = peerSectionOf(name) || {};
		var label = s.description || '';
		var server = peer.endpoint_host
			? peer.endpoint_host + (peer.endpoint_port ? ':' + peer.endpoint_port : '')
			: '';

		/* The probe already measures this every round; showing it is what lets
		 * somebody choose between two servers without guessing. Only while the
		 * tunnel is the one passing traffic, so the number is never stale. */
		var rtt = (fresh && !dead) ? mapOf(this.status && this.status.rtt)[name] : '';
		var traffic = [];
		if (f.rx || f.tx)
			traffic.push('↓ ' + humanBytes(f.rx) + '  ↑ ' + humanBytes(f.tx));
		if (rtt)
			traffic.push(rtt + ' ms');

		var btnConnect = E('button', {
			'class': 'cbi-button cbi-button-' + (up ? 'reset' : 'apply')
		}, [ up ? _('Disconnect') : _('Connect') ]);
		btnConnect.addEventListener('click', function () { self.toggle(name, up, btnConnect); });

		var btnDetails = E('button', {
			'class': 'cbi-button cbi-button-neutral'
		}, [ _('Settings') ]);
		btnDetails.addEventListener('click', function () { self.showDetails(name); });

		var btnDiag = E('button', {
			'class': 'cbi-button cbi-button-neutral'
		}, [ _('Diagnose') ]);
		btnDiag.addEventListener('click', function () { self.diagnose(name); });
		/* Only offer the diagnosis while something looks wrong; on a working
		 * tunnel it is one more button for no reason. */
		var showDiag = !fresh || dead;

		return E('div', { 'class': 'awg-row' }, [
			E('div', { 'class': 'awg-row-head' }, [
				E('span', { 'class': 'awg-dot ' + dotClass }, [ '\u25cf' ]),
				E('strong', {}, [ label || name ]),
				label ? E('span', { 'class': 'awg-ifname' }, [ name ]) : '',
				server ? E('span', { 'class': 'awg-server' }, [ server ]) : '',
				E('span', { 'class': 'awg-state' }, [
					state + (autoOn(s) ? '' : ' · ' + _('not started at boot'))
				]),
				E('span', { 'class': 'awg-traffic' }, [ traffic.join(' · ') ])
			]),
			E('div', { 'class': 'awg-row-actions' }, [
				btnConnect, btnDetails, showDiag ? btnDiag : ''
			]),
			E('div', { 'class': 'awg-details', 'id': 'awg-details-' + name,
				'style': 'display:none' })
		]);
	},

	renderPaste: function () {
		var self = this;
		var hasAny = awgIfaces().length > 0;

		this.pasteBox = E('textarea', {
			'class': 'cbi-input-textarea awg-paste',
			'rows': 3,
			'spellcheck': 'false',
			'placeholder': _('vpn://…  or  [Interface]\nPrivateKey = …\n[Peer]\nPublicKey = …\nEndpoint = host:port')
		});
		this.feedback = E('div', {});
		this.addButton = E('button', {
			'class': 'cbi-button cbi-button-action'
		}, [ _('Add') ]);
		// Explicit listener: the 'click' property of E() is not bound on this
		// LuCI version (it silently does nothing), and the Add button is the one
		// thing on this page that must never be a no-op.
		this.addButton.addEventListener('click', function () { self.addTunnel(); });

		/* The file AmneziaVPN saved is the same text as a paste, so reading it
		 * into the box is the whole feature; a hidden input keeps the button
		 * looking like the rest of the page instead of like a browser form. */
		this.fileInput = E('input', {
			'type': 'file',
			'accept': '.conf,.txt,text/plain',
			'style': 'display:none'
		});
		this.fileInput.addEventListener('change', function () {
			self.loadFile(this.files && this.files[0]);
			/* Cleared so choosing the same file twice fires again. */
			this.value = '';
		});
		this.fileButton = E('button', { 'class': 'cbi-button cbi-button-neutral' },
			[ _('Choose a file…') ]);
		this.fileButton.addEventListener('click', function () { self.fileInput.click(); });

		this.pasteBody = E('div', { 'style': hasAny ? 'display:none' : '' }, [
			this.pasteBox,
			E('div', { 'class': 'awg-paste-actions' },
				[ this.addButton, this.fileButton, this.fileInput ]),
			this.feedback
		]);

		/* Dropping a file on the box is the same gesture without the copy.
		 * Both drag events are cancelled, or the browser opens the file
		 * instead of handing it over. */
		[ 'dragenter', 'dragover' ].forEach(function (ev) {
			self.pasteBody.addEventListener(ev, function (e) {
				e.preventDefault();
				self.pasteBody.className = 'awg-drop';
			});
		});
		[ 'dragleave', 'dragend' ].forEach(function (ev) {
			self.pasteBody.addEventListener(ev, function (e) {
				e.preventDefault();
				self.pasteBody.className = '';
			});
		});
		this.pasteBody.addEventListener('drop', function (e) {
			e.preventDefault();
			self.pasteBody.className = '';
			var f = e.dataTransfer && e.dataTransfer.files && e.dataTransfer.files[0];
			if (f)
				self.loadFile(f);
		});

		/* Once there is a connection on the page the empty paste box is just a
		 * wall of blank space; collapse it behind a button until it is wanted. */
		this.pasteToggle = E('button', {
			'class': 'cbi-button cbi-button-add'
		}, [ hasAny ? _('Add another connection') : _('Add a connection') ]);
		this.pasteToggle.addEventListener('click', function () {
			var hidden = self.pasteBody.style.display === 'none';
			self.pasteBody.style.display = hidden ? '' : 'none';
			if (hidden) {
				while (self.feedback.firstChild)
					self.feedback.removeChild(self.feedback.firstChild);
				self.pasteBox.focus();
			}
		});

		return E('div', { 'class': 'awg-paste-wrap' }, [
			this.pasteToggle,
			this.pasteBody
		]);
	},

	showFeedback: function (parsed, okText) {
		var self = this;
		while (this.feedback.firstChild)
			this.feedback.removeChild(this.feedback.firstChild);
		/* New feedback means the picker is gone; its own Add is the only one
		 * that should ever be disabled. */
		this.addButton.disabled = false;

		(parsed.errors || []).forEach(function (e) {
			var where = e.line ? _('Line %d: ').format(e.line) : '';
			self.feedback.appendChild(E('div', { 'class': 'awg-error' }, [ where + e.message ]));
		});
		(parsed.warnings || []).forEach(function (w) {
			var where = w.line ? _('Line %d: ').format(w.line) : '';
			self.feedback.appendChild(E('div', { 'class': 'awg-warning' }, [ where + w.message ]));
		});
		if (okText)
			self.feedback.appendChild(E('div', { 'class': 'awg-ok' }, [ okText ]));
	},

	collapsePaste: function () {
		this.pasteBody.style.display = 'none';
		this.pasteToggle.textContent = _('Add another connection');
	},

	/* A file is the same text as a paste: read it into the box and say now,
	 * before Add is pressed, whether it parses. */
	loadFile: function (file) {
		var self = this;
		if (!file)
			return;
		var reader = new FileReader();
		reader.onload = function () {
			self.pasteBox.value = String(reader.result || '');
			var results = awgimport.parseAll(self.pasteBox.value);
			if (results.length > 1)
				self.showPicker(results);
			else if (results[0].errors && results[0].errors.length)
				self.showFeedback(results[0]);
			else
				self.showFeedback({ warnings: results[0].warnings || [] },
					_('Read %s.').format(file.name));
			self.pasteBox.focus();
		};
		reader.onerror = function () {
			ui.addNotification(null, E('p', {}, [
				_('Could not read that file.')
			]), 'danger');
		};
		reader.readAsText(file);
	},

	/* One paste can carry one connection or a dozen: a vpn:// link from
	 * AmneziaVPN's backup is a list of servers. Everything below works on one
	 * parsed connection; the picker decides how many of them are added. */
	addTunnel: function () {
		var self = this;
		var results = awgimport.parseAll(this.pasteBox.value);

		if (results.length > 1) {
			this.showPicker(results);
			return Promise.resolve();
		}

		var parsed = results[0];
		if (parsed.errors && parsed.errors.length) {
			this.showFeedback(parsed);
			this.pasteBox.focus();
			return Promise.resolve();
		}
		return this.addOne(parsed);
	},

	/* A link with several servers: tick the ones to add. The first is ticked
	 * already - it is what this page used to do on its own - and a container
	 * that cannot be parsed is shown with its reason instead of a checkbox
	 * that would fail. */
	showPicker: function (results) {
		var self = this;
		while (this.feedback.firstChild)
			this.feedback.removeChild(this.feedback.firstChild);
		/* One "Add" at a time: the paste box's own button can only re-run the
		 * same parse while the list is up. */
		this.addButton.disabled = true;

		this.feedback.appendChild(E('div', { 'class': 'awg-route-note' }, [
			_('This link contains %d connections. Tick the ones to add.')
				.format(results.length)
		]));

		var picks = [];
		results.forEach(function (r, idx) {
			var usable = !(r.errors && r.errors.length);
			var cb = E('input', { 'type': 'checkbox' });
			cb.checked = idx === 0 && usable;
			cb.disabled = !usable;
			picks.push({ box: cb, result: r });
			self.feedback.appendChild(E('label', { 'class': 'awg-mode awg-pick' }, [
				cb, ' ',
				E('strong', {}, [ (idx + 1) + '. ' + (r.label || r.peer.endpoint_host || '') ]),
				r.peer.endpoint_host
					? E('span', { 'class': 'awg-server' },
						[ r.peer.endpoint_host + ':' + (r.peer.endpoint_port || '') ])
					: '',
				usable ? '' : E('span', { 'class': 'awg-error' }, [ ' — ' + r.errors[0].message ])
			]));
		});

		var btn = E('button', { 'class': 'cbi-button cbi-button-apply' }, [ _('Add') ]);
		btn.addEventListener('click', function () { self.addChosen(picks, btn); });
		this.feedback.appendChild(E('div', { 'class': 'awg-paste-actions awg-pick-actions' }, [ btn ]));
	},

	/* Added one after another: each one needs its own name, and the name for
	 * the next is only free once the previous add has landed. */
	addChosen: function (picks, btn) {
		var self = this;
		var chosen = picks.filter(function (p) { return p.box.checked; });
		if (chosen.length === 0) {
			ui.addNotification(null, E('p', {}, [
				_('Tick at least one connection first.')
			]), 'warning');
			return Promise.resolve();
		}

		btn.disabled = true;
		this.addButton.disabled = true;
		var chain = Promise.resolve();
		var added = 0;
		chosen.forEach(function (p) {
			chain = chain.then(function () {
				return self.addOne(p.result, true).then(function (ok) {
					if (ok)
						added++;
				});
			});
		});

		return chain.then(function () {
			self.pasteBox.value = '';
			self.collapsePaste();
			ui.addNotification(null, E('p', {}, [
				_('%d connections were added.').format(added)
			]), added ? 'success' : 'danger');
			return self.reload();
		}).then(function () {
			btn.disabled = false;
			self.addButton.disabled = false;
		});
	},

	/* Add one parsed connection. `quiet` suppresses the per-connection toast,
	 * which is what the picker uses when several are added at once; the return
	 * value is what lets it count them. */
	addOne: function (parsed, quiet) {
		var self = this;
		var wasEmpty = awgIfaces().length === 0;
		var hasPolicy = !!uci.get('pbr', 'awgsplit_main', 'interface');
		var hasList = !!(uci.get('awgsplit', 'rules', 'dest') ||
			uci.get('awgsplit', 'rules', 'dest6'));
		var name = nextName();

		// The commit happens in a shell script on the router. rpcd's uci apply
		// answers "No data received" on this image (the frontend changes never
		// reach /tmp/.uci), and the script is also the only place that knows the
		// wg-quick -> UCI name mapping.
		var args = [ '--name', name, '--private-key', parsed.private_key ];
		/* The name the client gave the server ("Amsterdam") is only a
		 * display name; the interface stays awg0 because pbr and the
		 * watchdog point at that. */
		if (parsed.label)
			args.push('--label', parsed.label);

		if (parsed.mtu)
			args.push('--mtu', parsed.mtu);
		parsed.addresses.forEach(function (a) { args.push('--address', a); });
	/* The file's DNS line is kept with this connection; the DNS section decides
	 * whether it is used, and only while this is the connection carrying
	 * traffic. */
	(parsed.dns || []).forEach(function (d) { args.push('--dns', d); });

		args.push('--peer-key', parsed.peer.public_key);
		if (parsed.peer.preshared_key)
			args.push('--psk', parsed.peer.preshared_key);
		args.push('--endpoint-host', parsed.peer.endpoint_host);
		args.push('--endpoint-port', parsed.peer.endpoint_port || '51820');
		parsed.peer.allowed_ips.forEach(function (a) { args.push('--allowed-ip', a); });
		if (parsed.peer.persistent_keepalive)
			args.push('--keepalive', parsed.peer.persistent_keepalive);

		var awgMap = {
			jc: 'awg_jc', jmin: 'awg_jmin', jmax: 'awg_jmax',
			s1: 'awg_s1', s2: 'awg_s2', s3: 'awg_s3', s4: 'awg_s4',
			h1: 'awg_h1', h2: 'awg_h2', h3: 'awg_h3', h4: 'awg_h4',
			i1: 'awg_i1', i2: 'awg_i2', i3: 'awg_i3', i4: 'awg_i4', i5: 'awg_i5',
			headerprotectionkey: 'awg_header_protection_key',
			contentpaddingaddition: 'awg_content_padding_addition',
			rekeyaftertime: 'awg_rekey_after_time',
			rekeytimeout: 'awg_rekey_timeout',
			rejectaftertime: 'awg_reject_after_time',
			keepalivetimeout: 'awg_keepalive_timeout',
			maxhandshakeattempts: 'awg_max_handshake_attempts',
			randomtrailers: 'awg_random_trailers',
			disablecookies: 'awg_disable_cookies'
		};
		Object.keys(awgMap).forEach(function (k) {
			if (parsed.awg[k] !== undefined && parsed.awg[k] !== '')
				args.push('--awg', awgMap[k] + '=' + String(parsed.awg[k]));
		});

		this.addButton.disabled = true;

		return fs.exec('/usr/libexec/awg-split/add.sh', args)
			.then(function (res) {
				if (res.code !== 0)
					throw new Error((res.stderr || res.stdout || '').trim() ||
						_('the helper exited with code %d').format(res.code));
				if (!quiet) {
					self.pasteBox.value = '';
					if (parsed.warnings && parsed.warnings.length)
						self.showFeedback({ warnings: parsed.warnings });
					else
						self.collapsePaste();
				}

				/* The usual first-run expectation is that a pasted VPN is now
				 * the VPN. With no policy at all nothing would use it, so the
				 * first connection starts in "all traffic" mode. A second
				 * connection must not silently change what the first one does. */
				var firstRun = wasEmpty && !hasPolicy && !hasList;
				if (firstRun) {
					return self.reload().then(function () {
						self.modeGlobal.checked = true;
						self.syncMode();
						return self.applySplit().then(function (ok) {
							if (ok)
								ui.addNotification(null, E('p', {}, [
									_('All traffic now uses %s. You can change this under Split routing.').format(name)
								]), 'success');
							return self.reload();
						});
					}).then(function () { return true; });
				}

				if (!quiet)
					ui.addNotification(null, E('p', {}, [
						_('%s was added and is connecting.').format(name)
					]), 'success');
				/* The new tunnel joins the egress order; without persisting it
				 * the watchdog would never see it (the Apply button is gone). */
				return self.reload().then(function () {
					return self.applyFailover();
				}).then(function () { return true; });
			})
			.catch(function (err) {
				self.showFeedback({ errors: [{ message:
					_('The router rejected the change: %s').format(err && err.message || err) }] });
				return false;
			})
			.then(function (ok) {
				self.addButton.disabled = false;
				return ok;
			});
	},

	renderSplit: function () {
		var self = this;
		var mode = uci.get('awgsplit', 'main', 'mode') || 'split';

		this.destBox = E('textarea', {
			'class': 'cbi-input-textarea awg-paste',
			'rows': 3,
			'spellcheck': 'false',
			'placeholder': _('1.1.1.1\n8.8.8.0/24\n2606:4700::/32\n\nOne per line, or separated by spaces and commas. # starts a comment. Addresses and networks only - names are not resolved by the router.')
		});
		this.destBox.value = this.destTextFromUci();

		this.destSummary = E('span', { 'class': 'awg-summary-text' });
		this.destFeedback = E('div', {});
		/* The list is addresses by design, and "resolve it and paste the
		 * address" is not something a user can do from a phone. This button
		 * does that one step through the WAN resolvers. */
		this.resolveBtn = E('button', { 'class': 'cbi-button cbi-button-neutral' },
			[ _('Look up names') ]);
		this.resolveBtn.addEventListener('click', function () { self.resolveNames(); });
		this.resolveNote = E('span', { 'class': 'awg-route-note' });
		this.resolveWrap = E('div', { 'class': 'awg-paste-actions', 'style': 'display:none' },
			[ this.resolveBtn, this.resolveNote ]);
		this.destSaved = E('span', { 'class': 'awg-ok awg-saved' });
		this.setCount = E('div', { 'class': 'awg-setcount' });
		this.modeNote = E('div', { 'class': 'awg-route-note' }, [
			_('Every destination goes through the tunnel; the list is kept for split mode.')
		]);

		/* With IPv4 destinations only, the same sites are still reachable over
		 * IPv6 straight through the WAN. That is the one leak the address list
		 * cannot see; the switch is off by default and becomes one fw4 rule. */
		this.blockV6Box = E('input', { 'type': 'checkbox' });
		this.blockV6Box.checked = uci.get('awgsplit', 'main', 'block_v6') === '1';
		this.blockV6Box.addEventListener('change', function () {
			self.destSaved.textContent = '';
			self.applySplit();
		});
		this.blockV6Note = E('div', { 'class': 'awg-route-note' }, [
			_('Without this, IPv6 traffic for the same sites goes around the VPN. It only applies while no IPv6 destinations are listed.')
		]);

		/* The device side. pbr matches the source as well, and "only the TV
		 * goes through the VPN" is the question a household actually asks. An
		 * empty list is pbr's own meaning for "any device". */
		this.srcBox = E('textarea', {
			'class': 'cbi-input-textarea awg-paste',
			'rows': 2,
			'spellcheck': 'false',
			'placeholder': _('192.168.1.50\n192.168.1.0/24\n\nLeave this empty to let every device on the network use this.')
		});
		this.srcBox.value = this.srcTextFromUci();
		this.srcSummary = E('span', { 'class': 'awg-summary-text' });
		this.srcFeedback = E('div', {});

		this.modeGlobal = E('input', { 'type': 'radio', 'name': 'awg-split-mode', 'value': 'global' });
		this.modeSplit = E('input', { 'type': 'radio', 'name': 'awg-split-mode', 'value': 'split' });
		if (mode === 'global')
			this.modeGlobal.checked = true;
		else
			this.modeSplit.checked = true;

		this.applyBtn = E('button', { 'class': 'cbi-button cbi-button-apply' }, [ _('Apply split routing') ]);
		this.applyBtn.addEventListener('click', function () { self.applySplit(); });

		/* The list is not read in "all traffic" mode. Leaving an editable box
		 * there would invite a user to type a list that never routes. */
		this.syncMode = function () {
			var global = self.modeGlobal.checked;
			self.destBox.disabled = global;
			self.blockV6Box.disabled = global;
			self.modeNote.style.display = global ? '' : 'none';
			/* A disabled box cannot be rewritten by the lookup button, and a
			 * button that does nothing is worse than no button. */
			if (global && self.resolveWrap)
				self.resolveWrap.style.display = 'none';
		};
		/* The list is the one control that waited for a button while the rest
		 * of the page applies on its own, so a list typed and left behind was
		 * simply lost. Apply once the typing stops; a half-typed line is an
		 * error, so nothing is written until the box parses clean. */
		this.scheduleSplit = function () {
			if (self.splitTimer)
				clearTimeout(self.splitTimer);
			self.splitTimer = setTimeout(function () {
				self.splitTimer = null;
				/* Nothing typed is written while there is no tunnel to
				 * send it to; that case keeps the button and its warning. */
				if (awgIfaces().length === 0)
					return;
				var parsed = dests.parseList(self.destBox.value);
				if (parsed.errors.length ||
				    (parsed.v4.length === 0 && parsed.v6.length === 0))
					return;
				/* A half-typed device list is the same rule: nothing is
				 * written until both boxes parse clean. */
				if (dests.parseList(self.srcBox.value).errors.length)
					return;
				self.applySplit();
			}, 1200);
		};

		/* The mode is a routing decision like any other. All traffic needs no
		 * list, so it applies at once; "only the destinations below" waits
		 * until there is something to route, which scheduleSplit checks. */
		var onMode = function () {
			self.syncMode();
			self.destSaved.textContent = '';
			if (awgIfaces().length === 0)
				return;
			if (self.modeGlobal.checked)
				self.applySplit();
			else
				self.scheduleSplit();
		};
		this.modeGlobal.addEventListener('change', onMode);
		this.modeSplit.addEventListener('change', onMode);
		this.syncMode();

		var onInput = function () {
			self.destSaved.textContent = '';
			self.previewDest();
			self.scheduleSplit();
		};
		this.destBox.addEventListener('input', onInput);
		this.destBox.addEventListener('change', onInput);

		var onSrcInput = function () {
			self.destSaved.textContent = '';
			self.previewSrc();
			self.scheduleSplit();
		};
		this.srcBox.addEventListener('input', onSrcInput);
		this.srcBox.addEventListener('change', onSrcInput);

		this.previewDest();
		this.previewSrc();
		this.refreshStatus();

		return E('div', { 'class': 'cbi-section awg-card' }, [
			E('h3', {}, [ _('Split routing') ]),
			E('div', { 'class': 'awg-route-note' }, [
				_('Only this list decides what uses the VPN. AllowedIPs in the pasted file does not; the first working connection in Connection order carries it.')
			]),
			E('div', { 'class': 'awg-modes' }, [
				E('label', { 'class': 'awg-mode' }, [ this.modeGlobal, ' ',
					_('All traffic through the VPN') ]),
				E('label', { 'class': 'awg-mode' }, [ this.modeSplit, ' ',
					_('Only the destinations below') ])
			]),
			this.modeNote,
			this.destBox,
			E('div', { 'class': 'awg-summary' }, [ this.destSummary, this.applyBtn, this.destSaved ]),
			this.destFeedback,
			this.resolveWrap,
			E('label', { 'class': 'awg-mode' }, [ this.blockV6Box, ' ',
				_('Block IPv6 while only IPv4 is routed') ]),
			this.blockV6Note,
			E('div', { 'class': 'awg-subhead' }, [ _('Only these devices') ]),
			E('div', { 'class': 'awg-route-note' }, [
				_('Leave this empty to let every device on the network use what is above. Addresses or networks of the devices that should.')
			]),
			this.srcBox,
			E('div', { 'class': 'awg-summary' }, [ this.srcSummary ]),
			this.srcFeedback,
			this.setCount
		]);
	},

	/* The router's resolver is a second path into the internet, and it does not
	 * follow the split list: it follows whichever connection is carrying
	 * traffic. One switch, on by default, because a VPN that still answers name
	 * queries on the WAN leaks more than the traffic it was meant to protect.
	 *
	 * When no connection works, what happens to lookups is a separate choice
	 * from what happens to traffic: blocking them keeps them inside the tunnel
	 * and lets them fail rather than leak, while allowing them hands them to
	 * the normal resolver. Both switches use the positive form - ticked means
	 * blocked - so the page never asks the user to reason about a double
	 * negative while the internet is already down.
	 *
	 * What it cannot do is said on screen rather than left to be discovered: a
	 * file without a DNS line, or no working tunnel, and the note under the box
	 * names the one that applies. */
	renderDns: function () {
		var self = this;
		var saved = uci.get('awgsplit', 'main', 'dns_tunnel');

		this.dnsBox = E('input', { 'type': 'checkbox' });
		/* A missing option is an install from before this switch existed,
		 * which had no DNS handling at all; the intended state is on. */
		this.dnsBox.checked = !(saved === '0');
		this.dnsState = E('div', { 'class': 'awg-route-note' });
		this.dnsSaved = E('span', { 'class': 'awg-ok awg-saved' });
		this.dnsBox.addEventListener('change', function () {
			self.dnsSaved.textContent = '';
			self.setDnsTunnel(self.dnsBox.checked);
		});

		/* On by default: a resolver that quietly asks the internet because the
		 * tunnel dropped is exactly the leak this card exists to prevent. */
		this.dnsFallbackBox = E('input', { 'type': 'checkbox' });
		this.dnsFallbackBox.checked = uci.get('awgsplit', 'main', 'dns_fallback') !== '1';
		this.dnsFallbackBox.disabled = !this.dnsBox.checked;
		this.dnsFallbackBox.addEventListener('change', function () {
			self.dnsSaved.textContent = '';
			self.setDnsFallback(self.dnsFallbackBox.checked);
		});

		this.updateDnsState();

		return E('div', {}, [
			E('div', { 'class': 'awg-subhead' }, [ _('DNS') ]),
			E('label', { 'class': 'awg-mode' }, [ this.dnsBox, ' ',
				_('Use the VPN\'s DNS server') ]),
			E('div', { 'class': 'awg-route-note' }, [
				_('Lookups go to the DNS server in the pasted file, through the connection carrying traffic. A server name is always looked up on the normal internet, so the tunnel can start.')
			]),
			E('label', { 'class': 'awg-mode' }, [ this.dnsFallbackBox, ' ',
				_('Block DNS while the VPN is down') ]),
			this.dnsState,
			E('div', { 'class': 'awg-summary' }, [ this.dnsSaved ])
		]);
	},

	/* One sentence, and only what can be checked: status.sh reports whether the
	 * resolver is really pointed into the tunnel right now, and whether it is
	 * refusing on purpose, not what the options say. */
	updateDnsState: function () {
		if (!this.dnsState || !this.dnsBox)
			return;
		var active = !!(this.status && this.status.dns);
		var blocked = !!(this.status && this.status.dns_blocked);
		/* dns.sh records which connection carries the lookups. */
		var name = uci.get('awgsplit', 'dns', 'iface');
		var label = name ? (labelOf(name) || name) : '';
		var fallback = uci.get('awgsplit', 'main', 'dns_fallback') === '1';
		var text;

		if (this.dnsFallbackBox)
			this.dnsFallbackBox.disabled = !this.dnsBox.checked;

		if (!this.dnsBox.checked)
			text = _('Name lookups use the normal internet.');
		else if (active && label)
			text = _('Name lookups are going through %s.').format(label);
		else if (active)
			text = _('Name lookups are going through the VPN.');
		else if (blocked)
			text = _('VPN is down — name lookups are blocked.');
		else if (fallback && !this.anyHasDns())
			text = _('This connection has no DNS server in its file, so lookups use the normal internet.');
		else if (fallback)
			text = _('VPN is down — name lookups use the normal internet.');
		else if (!this.carrierHasDns())
			text = _('This connection has no DNS server in its file; lookups stay blocked while the VPN is down.');
		else
			text = _('VPN is down — name lookups are blocked.');

		this.dnsState.textContent = text;
	},

	/* Some connection on the page has a DNS server to offer. When none does,
	 * there is nothing to keep inside a tunnel and the normal resolver is the
	 * only possible answer, even with the fallback off. */
	anyHasDns: function () {
		return awgIfaces().some(function (s) {
			return !!uci.get('awgsplit', 'dns_' + s['.name'], 'server');
		});
	},

	/* The DNS line that matters is the one on the connection carrying traffic;
	 * before the first Apply there is no policy yet, and any of them is a fair
	 * answer to "would lookups have somewhere to go?". */
	carrierHasDns: function () {
		var names = awgIfaces().map(function (s) { return s['.name']; });
		var carrier = listOf(uci.get('pbr', 'awgsplit_main', 'interface'))
			.filter(function (n) { return names.indexOf(n) >= 0; });
		var candidates = carrier.length ? carrier : names;
		return candidates.some(function (n) {
			return !!uci.get('awgsplit', 'dns_' + n, 'server');
		});
	},

	setDnsTunnel: function (on) {
		var self = this;
		this.dnsBox.disabled = true;
		return fs.exec('/usr/libexec/awg-split/dns.sh', [ '--set', on ? '1' : '0' ])
			.then(function (res) {
				if (res.code !== 0)
					throw new Error((res.stderr || res.stdout || '').trim() ||
						_('the helper exited with code %d').format(res.code));
				return self.reloadAll();
			})
			.then(function () {
				self.dnsSaved.textContent = _('Saved.');
				setTimeout(function () {
					if (self.dnsSaved)
						self.dnsSaved.textContent = '';
				}, 3000);
			})
			.catch(function (err) {
				ui.addNotification(null, E('p', {}, [
					_('Could not apply: %s').format(err && err.message || err)
				]), 'danger');
				/* Show what the router decided, not what was clicked. */
				return self.reloadAll().then(function () {
					self.dnsBox.checked = !(uci.get('awgsplit', 'main', 'dns_tunnel') === '0');
					self.updateDnsState();
				});
			})
			.then(function () { self.dnsBox.disabled = false; });
	},

	setDnsFallback: function (on) {
		var self = this;
		this.dnsFallbackBox.disabled = true;
		return fs.exec('/usr/libexec/awg-split/dns.sh', [ '--set-fallback', on ? '0' : '1' ])
			.then(function (res) {
				if (res.code !== 0)
					throw new Error((res.stderr || res.stdout || '').trim() ||
						_('the helper exited with code %d').format(res.code));
				return self.reloadAll();
			})
			.then(function () {
				self.dnsSaved.textContent = _('Saved.');
				setTimeout(function () {
					if (self.dnsSaved)
						self.dnsSaved.textContent = '';
				}, 3000);
			})
			.catch(function (err) {
				ui.addNotification(null, E('p', {}, [
					_('Could not apply: %s').format(err && err.message || err)
				]), 'danger');
				return self.reloadAll().then(function () {
					self.dnsFallbackBox.checked =
						uci.get('awgsplit', 'main', 'dns_fallback') !== '1';
					self.updateDnsState();
				});
			})
			.then(function () {
				self.dnsFallbackBox.disabled = !self.dnsBox.checked;
			});
	},

	/* The resolver's state lives in awgsplit (the option and the servers) and
	 * network (the host route). reload() re-reads both; the note also needs the
	 * live answer from status.sh. */
	reloadAll: function () {
		var self = this;
		return self.reload().then(function () { return self.refreshStatus(); });
	},

	/* Failover is its own card: the egress order, the fail-open choice and the
	 * DNS switch are all about what happens when a tunnel dies, which is a
	 * different question from what goes through it. Changes apply on their own
	 * (debounced below), so a reordered list cannot be lost by leaving the page
	 * without pressing Apply. */
	renderFailover: function (dns) {
		var self = this;

		this.viaOrder = this.viaFromUci();
		this.viaBox = E('div', { 'class': 'awg-via' });
		this.renderVia();

		/* The switch is the positive form of fail_open: ticked is the safe
		 * choice (the listed traffic waits for the VPN), and the helper still
		 * receives the option it always did. "If every connection fails, let
		 * traffic use the normal internet" was the sentence users had to read
		 * twice, so the page asks the question the other way round. */
		this.failOpen = E('input', { 'type': 'checkbox' });
		this.failOpen.checked = uci.get('awgsplit', 'main', 'fail_open') !== '1';

		this.wanBanner = E('div', { 'class': 'awg-banner', 'style': 'display:none' }, [
			_('The router has no internet right now. These options decide what happens to VPN traffic meanwhile.')
		]);
		this.failoverNote = E('div', { 'class': 'awg-route-note awg-note' });
		this.lastSwitch = E('div', { 'class': 'awg-route-note' });
		this.failoverSaved = E('span', { 'class': 'awg-ok awg-saved' });
		this.failOpen.addEventListener('change', function () {
			self.failoverSaved.textContent = '';
			self.scheduleFailover();
		});

		this.updateFailoverNote();

		return E('div', { 'class': 'cbi-section awg-card' }, [
			E('h3', {}, [ _('If the VPN drops') ]),
			E('div', { 'class': 'cbi-map-descr' }, [
				_('Which connection is used first, and what happens when none of them work.')
			]),
			this.wanBanner,
			this.failoverNote,
			this.lastSwitch,
			E('div', { 'class': 'awg-via-label' }, [ _('Connection order') ]),
			this.viaBox,
			E('label', { 'class': 'awg-mode awg-failopen' }, [ this.failOpen, ' ',
				_('Block listed traffic while the VPN is down') ]),
			E('div', { 'class': 'awg-route-note' }, [
				_('It waits for the VPN instead of going out unprotected.')
			]),
			E('div', { 'class': 'awg-summary' }, [ this.failoverSaved ]),
			dns
		]);
	},

	/* One pbr reload per burst of arrow clicks, not one per click. */
	scheduleFailover: function () {
		var self = this;
		if (this.failoverTimer)
			clearTimeout(this.failoverTimer);
		this.failoverTimer = setTimeout(function () {
			self.failoverTimer = null;
			self.applyFailover();
		}, 400);
	},

	applyFailover: function () {
		var self = this;
		var names = awgIfaces().map(function (s) { return s['.name']; });
		this.viaOrder = this.viaOrder.filter(function (n) {
			return names.indexOf(n) >= 0;
		});
		if (this.viaOrder.length === 0) {
			ui.addNotification(null, E('p', {}, [
				_('Add a connection to choose an egress.')
			]), 'warning');
			return Promise.resolve(false);
		}
		this.failoverSaved.textContent = '';
		return fs.exec('/usr/libexec/awg-split/set-egress.sh', [
			'--via', this.viaOrder.join(' '),
			'--fail-open', this.failOpen.checked ? '0' : '1'
		]).then(function (res) {
			if (res.code !== 0)
				throw new Error((res.stderr || res.stdout || '').trim() ||
					_('the helper exited with code %d').format(res.code));
			return self.reload();
		}).then(function () {
			/* Only the traffic sentence depends on fail-open; the DNS one
			 * has its own switch and is refreshed with the status. */
			self.updateDnsState();
			self.failoverSaved.textContent = _('Saved.');
			setTimeout(function () {
				if (self.failoverSaved)
					self.failoverSaved.textContent = '';
			}, 3000);
			return true;
		}).catch(function (err) {
			ui.addNotification(null, E('p', {}, [
				_('Could not apply: %s').format(err && err.message || err)
			]), 'danger');
			return false;
		});
	},

	updateFailoverNote: function () {
		var self = this;
		if (!this.failoverNote)
			return;

		/* The DNS sentence below the switch mirrors fail-open, so it is
		 * refreshed on the same poll as this note. */
		this.updateDnsState();

		/* When the policy last moved. Somebody who was not watching the page
		 * has no other way to know failover did anything at all. */
		if (this.lastSwitch) {
			var last = parseInt(this.status && this.status.last_switch, 10) || 0;
			var age = last > 0 ? Math.floor(Date.now() / 1000) - last : -1;
			this.lastSwitch.textContent = (age > 0 && age < 604800)
				? _('Split routing last changed %s.').format(humanAge(age))
				: '';
		}

		/* "No internet" and "the VPN is down" are two different failures, and
		 * the page used to describe both with the same sentence. That is what
		 * made the options look broken on a router that simply had no WAN. */
		var noWan = !!(this.status && this.status.wan === 0);
		if (this.wanBanner)
			this.wanBanner.style.display = noWan ? '' : 'none';

		var active = uci.get('pbr', 'awgsplit_main', 'interface');
		var enabled = uci.get('pbr', 'awgsplit_main', 'enabled');
		/* pbr stores the policy interface as a list; LuCI hands back an array
		 * for a list option, a string after the watchdog has rewritten it. */
		var activeList = Array.isArray(active) ? active : (active ? [ active ] : []);

		/* Before the first Apply there is no policy at all, and "no tunnel is up"
		 * would be a lie on a page that shows two connected tunnels above. */
		var hasList = !!(uci.get('awgsplit', 'rules', 'dest') ||
			uci.get('awgsplit', 'rules', 'dest6'));
		if (!activeList.length && !hasList) {
			this.failoverNote.textContent = _('Nothing is routed through a tunnel yet; apply a list under Split routing first.');
			return;
		}

		/* The advanced page can delete or re-protocol the interface behind this
		 * page's back. Saying "currently using awg0" while awg0 is gone would
		 * be worse than saying nothing. */
		var names = awgIfaces().map(function (s) { return s['.name']; });
		if (activeList.length && !activeList.some(function (n) {
			return names.indexOf(n) >= 0;
		})) {
			this.failoverNote.textContent = _('Split routing is still set up for %s, which is gone. Apply the list again to use a connection that exists.').format(activeList.join(', '));
			return;
		}

		/* The list survived the removal of the tunnel that carried it. Saying
		 * "no tunnel is up" would hide the fact that nothing points the list
		 * anywhere until it is applied again. */
		if (!activeList.length) {
			this.failoverNote.textContent = _('The split list is saved but not applied; press Apply split routing.');
			return;
		}

		if (noWan) {
			this.failoverNote.textContent = _('The router has no internet right now; waiting for the network.');
			return;
		}

		/* "Currently using" must mean a tunnel with a fresh handshake, not just
		 * a name written into the policy. The watchdog uses the same signal. */
		var now = Math.floor(Date.now() / 1000);
		var limit = staleLimit();
		var deadNames = String((this.status && this.status.dead) || '')
			.split(/\s+/);
		var probeDead = activeList.some(function (n) {
			return deadNames.indexOf(n) >= 0;
		});
		var healthy = activeList.filter(function (n) {
			var st = dumpOf(self.dump, n);
			var f = self.facts[n] || {};
			return !!(st && st.up && f.handshake > 0 &&
				(now - f.handshake) < limit && deadNames.indexOf(n) < 0);
		});
		var haveFacts = Object.keys(this.facts || {}).length > 0;
		var open = uci.get('awgsplit', 'main', 'fail_open') === '1';

		if (String(enabled) !== '1') {
			/* Fail-open stops matching the policy; the row still tells the
			 * truth about a tunnel that handshakes but passes nothing. */
			this.failoverNote.textContent = probeDead
				? (open
					? _('Traffic is not getting through %s; it is using the normal internet.').format(labelList(activeList))
					: _('Traffic is not getting through %s; listed traffic is blocked.').format(labelList(activeList)))
				: (open
					? _('VPN is down; listed traffic is using the normal internet.')
					: _('VPN is down; listed traffic is blocked.'));
		}
		else if (haveFacts && healthy.length === 0) {
			if (probeDead) {
				/* The handshake is fresh but the probe is not: saying "has not
				 * answered recently" would describe the wrong failure. */
				this.failoverNote.textContent = open
					? _('%s is not passing traffic; listed traffic is using the normal internet.').format(labelList(activeList))
					: _('%s is not passing traffic; listed traffic is blocked.').format(labelList(activeList));
			}
			else {
				this.failoverNote.textContent = open
					? _('%s has not answered recently; listed traffic is using the normal internet.').format(labelList(activeList))
					: _('%s has not answered recently; listed traffic is blocked.').format(labelList(activeList));
			}
		}
		else {
			this.failoverNote.textContent = _('Using %s.')
				.format(labelList(healthy.length ? healthy : activeList));
		}
	},

	viaFromUci: function () {
		var names = awgIfaces().map(function (s) { return s['.name']; });
		var saved = uci.get('awgsplit', 'rules', 'via');
		var order = [];
		listOf(saved).forEach(function (v) {
			String(v).split(/\s+/).forEach(function (n) {
				if (n.length > 0)
					order.push(n);
			});
		});
		order = order.filter(function (n) { return names.indexOf(n) >= 0; });
		names.forEach(function (n) {
			if (order.indexOf(n) < 0)
				order.push(n);
		});
		return order;
	},

	renderVia: function () {
		var self = this;
		while (this.viaBox.firstChild)
			this.viaBox.removeChild(this.viaBox.firstChild);

		if (this.viaOrder.length === 0) {
			this.viaBox.appendChild(E('div', { 'class': 'awg-route-note' }, [
				_('Add a connection to set the order.')
			]));
			return;
		}

		this.viaOrder.forEach(function (name, idx) {
			var label = labelOf(name) || name;
			var up = E('button', {
				'class': 'cbi-button cbi-button-neutral awg-via-btn',
				'aria-label': _('Move %s up').format(label),
				'title': _('Move %s up').format(label)
			}, [ '▲' ]);
			var down = E('button', {
				'class': 'cbi-button cbi-button-neutral awg-via-btn',
				'aria-label': _('Move %s down').format(label),
				'title': _('Move %s down').format(label)
			}, [ '▼' ]);
			up.disabled = idx === 0;
			down.disabled = idx === self.viaOrder.length - 1;
			up.addEventListener('click', function () { self.moveVia(idx, -1); });
			down.addEventListener('click', function () { self.moveVia(idx, 1); });

			self.viaBox.appendChild(E('div', { 'class': 'awg-via-row' }, [
				E('span', { 'class': 'awg-via-index' }, [ String(idx + 1) + '.' ]),
				E('strong', {}, [ label ]),
				label !== name ? E('span', { 'class': 'awg-ifname' }, [ name ]) : '',
				up, down
			]));
		});
	},

	moveVia: function (idx, delta) {
		var j = idx + delta;
		if (j < 0 || j >= this.viaOrder.length)
			return;
		var t = this.viaOrder[idx];
		this.viaOrder[idx] = this.viaOrder[j];
		this.viaOrder[j] = t;
		this.renderVia();
		this.scheduleFailover();
	},

	destTextFromUci: function () {
		var out = [];
		[ 'dest', 'dest6' ].forEach(function (opt) {
			var v = uci.get('awgsplit', 'rules', opt);
			if (!v)
				return;
			if (Array.isArray(v))
				out = out.concat(v);
			else
				out.push(v);
		});
		return out.join('\n');
	},

	previewDest: function () {
		var self = this;
		var parsed = dests.parseList(this.destBox.value);
		this.pending = parsed;

		/* The lookup note belongs to one attempt; the box has changed since. */
		if (this.resolveNote)
			this.resolveNote.textContent = '';

		this.destSummary.textContent = dests.summary(parsed) || _('no destinations yet');

		/* Nothing to guard when the policy already carries IPv6, and the
		 * switch is meaningless in all-traffic mode, where ::/0 is routed. */
		if (this.blockV6Box)
			this.blockV6Box.disabled = this.modeGlobal.checked || parsed.v6.length > 0;

		while (this.destFeedback.firstChild)
			this.destFeedback.removeChild(this.destFeedback.firstChild);

		parsed.errors.slice(0, 5).forEach(function (e) {
			self.destFeedback.appendChild(E('div', { 'class': 'awg-error' }, [
				_('Line %d: %s').format(e.line, e.message)
			]));
		});
		if (parsed.warnings.length) {
			self.destFeedback.appendChild(E('div', { 'class': 'awg-warning' }, [
				parsed.warnings.length === 1 ? parsed.warnings[0].message
					: _('%d entries look like private addresses; they usually do not need the tunnel.')
						.format(parsed.warnings.length)
			]));
		}
		/* A name is the one error this page can fix by itself, so the button
		 * appears next to the message rather than in a help text. */
		if (this.resolveWrap)
			this.resolveWrap.style.display =
				(parsed.domains.length && !this.destBox.disabled) ? '' : 'none';
	},

	/* The device list: same parser, but a private address is what a LAN device
	 * normally is, so its warning is not repeated here. */
	previewSrc: function () {
		var self = this;
		var parsed = dests.parseList(this.srcBox.value);
		this.srcSummary.textContent = dests.summary(parsed) || _('every device');

		while (this.srcFeedback.firstChild)
			this.srcFeedback.removeChild(this.srcFeedback.firstChild);

		parsed.errors.slice(0, 5).forEach(function (e) {
			self.srcFeedback.appendChild(E('div', { 'class': 'awg-error' }, [
				_('Line %d: %s').format(e.line, e.message)
			]));
		});
	},

	srcTextFromUci: function () {
		var out = [];
		[ 'src', 'src6' ].forEach(function (opt) {
			var v = uci.get('awgsplit', 'rules', opt);
			if (!v)
				return;
			if (Array.isArray(v))
				out = out.concat(v);
			else
				out.push(v);
		});
		return out.join('\n');
	},

	/* Ask the WAN what these names are and put the addresses where the names
	 * were. Nothing is invented: a name that does not resolve stays in the box
	 * and the note says how many did. */
	resolveNames: function () {
		var self = this;
		var names = (this.pending && this.pending.domains) || [];
		if (names.length === 0)
			return Promise.resolve();

		this.resolveBtn.disabled = true;
		this.resolveNote.textContent = '';
		return fs.exec('/usr/libexec/awg-split/resolve.sh', names.slice(0, 20))
			.then(function (res) {
				var found = {}, missing = 0;
				(res.stdout || '').split('\n').forEach(function (line) {
					var p = line.trim().split(/\s+/);
					if (p[0] === 'ok' && p[1] && p[2])
						(found[p[1]] = found[p[1]] || []).push(p[2]);
					else if (p[0] === 'fail')
						missing++;
				});
				var keys = Object.keys(found);
				if (keys.length === 0) {
					self.resolveNote.textContent =
						_('None of these names could be looked up.');
					return;
				}
				self.destBox.value = self.rewriteDomains(self.destBox.value, found);
				self.destSaved.textContent = '';
				self.previewDest();
				/* The rewrite is an edit like any other; it is written once
				 * the box parses clean, which it now does. */
				self.scheduleSplit();
				self.resolveNote.textContent = missing
					? _('Looked up %d names; %d did not resolve and are left in the list.')
						.format(keys.length, missing)
					: _('Looked up %d names.').format(keys.length);
			})
			.catch(function (err) {
				ui.addNotification(null, E('p', {}, [
					_('Could not look the names up: %s').format(err && err.message || err)
				]), 'danger');
			})
			.then(function () {
				self.resolveBtn.disabled = false;
			});
	},

	/* Replace each resolved name with its address(es), one per line, and leave
	 * every other token (addresses, comments) exactly where it was. A
	 * dual-stack name becomes two lines, because one of the two would send
	 * half of that server's traffic around the tunnel. */
	rewriteDomains: function (text, map) {
		var out = [];
		String(text).split(/\r?\n/).forEach(function (line) {
			var hash = line.indexOf('#');
			var body = hash >= 0 ? line.slice(0, hash) : line;
			var comment = hash >= 0 ? line.slice(hash).trim() : '';
			var kept = [];
			body.split(/[,\s]+/).forEach(function (tok) {
				if (tok.length === 0)
					return;
				var hit = map[tok];
				if (hit && hit.length)
					hit.forEach(function (a) { kept.push(a); });
				else
					kept.push(tok);
			});
			if (kept.length)
				out.push(kept.join('\n'));
			if (comment.length)
				out.push(comment);
		});
		return out.join('\n');
	},

	/* Which connection the policy should name. It used to be the first
	 * interface in UCI order, which is not the same thing as the one carrying
	 * traffic: with two connections and the first of them disconnected,
	 * pressing Apply pointed the list - and the resolver - at a dead tunnel
	 * until the watchdog's next round, and a flapping pair can hold that off
	 * for recover_after. Egress order first, health second, UCI order last. */
	applyIface: function () {
		var self = this;
		var names = awgIfaces().map(function (s) { return s['.name']; });
		var order = (this.viaOrder || []).filter(function (n) {
			return names.indexOf(n) >= 0;
		});
		var now = Math.floor(Date.now() / 1000);
		var limit = staleLimit();
		var deadNames = String((this.status && this.status.dead) || '').split(/\s+/);
		var usable = order.filter(function (n) {
			var st = dumpOf(self.dump, n);
			var f = self.facts[n] || {};
			return !!(st && st.up && f.handshake > 0 &&
				(now - f.handshake) < limit && deadNames.indexOf(n) < 0);
		});
		return usable.length ? usable[0] : (order[0] || names[0] || '');
	},

	/* One apply at a time. The list now applies by itself, so a debounced run
	 * can start while the previous one is still writing UCI - two helpers
	 * deleting and recreating the same sections is how a half-written policy
	 * appears. */
	applySplit: function () {
		var self = this;
		this.splitChain = (this.splitChain || Promise.resolve()).then(function () {
			return self.applySplitNow();
		});
		return this.splitChain;
	},

	applySplitNow: function () {
		var self = this;
		var ifaces = awgIfaces();

		if (ifaces.length === 0) {
			ui.addNotification(null, E('p', {}, [
				_('Add a connection first: split routing needs a tunnel to send traffic to.')
			]), 'warning');
			return Promise.resolve(false);
		}

		var parsed = this.pending || dests.parseList(this.destBox.value);
		var srcs = dests.parseList(this.srcBox.value);
		var mode = this.modeGlobal.checked ? 'global' : 'split';

		/* An empty policy is rejected by pbr (errorPolicyNoSrcDest) and used to
		 * fail silently: the count simply disappeared. Say what is missing. */
		if (mode === 'split' && parsed.v4.length === 0 && parsed.v6.length === 0) {
			ui.addNotification(null, E('p', {}, [
				_('Add at least one destination, or choose All traffic through the VPN.')
			]), 'warning');
			return Promise.resolve(false);
		}
		/* The device list has no "leave it out" reading: a typo there would
		 * silently apply the policy to nobody, so it holds the apply back. */
		if (srcs.errors.length) {
			ui.addNotification(null, E('p', {}, [
				_('Fix the device list first: it has an entry that is not an address.')
			]), 'warning');
			return Promise.resolve(false);
		}

		/* Unreadable lines are shown next to the box and left out; the rest is
		 * still applied. That is the point of "a paste never fails as a whole". */
		var args = [
			'--iface', this.applyIface(),
			'--mode', mode,
			'--v4', parsed.v4.join('\n'),
			'--v6', parsed.v6.join('\n'),
			'--src', srcs.v4.join('\n'),
			'--src6', srcs.v6.join('\n'),
			'--block-v6', this.blockV6Box.checked ? '1' : '0'
		];

		this.applyBtn.disabled = true;
		this.destSaved.textContent = '';
		return fs.exec('/usr/libexec/awg-split/apply.sh', args)
			.then(function (res) {
				if (res.code !== 0)
					throw new Error((res.stderr || res.stdout || '').trim() ||
						_('the helper exited with code %d').format(res.code));
				uci.unload('awgsplit');
				return uci.load('awgsplit').catch(function () {});
			})
			.then(function () { return self.refreshStatus(); })
			.then(function () {
				self.destSaved.textContent = _('Saved.');
				/* The list now applies by itself, so the marker has to clear
				 * on its own too, instead of waiting for the next click. */
				if (self.splitSavedTimer)
					clearTimeout(self.splitSavedTimer);
				self.splitSavedTimer = setTimeout(function () {
					if (self.destSaved)
						self.destSaved.textContent = '';
				}, 3000);
				return true;
			})
			.catch(function (err) {
				ui.addNotification(null, E('p', {}, [
					_('Could not apply: %s').format(err && err.message || err)
				]), 'danger');
				return false;
			})
			.then(function (ok) {
				self.applyBtn.disabled = false;
				return ok;
			});
	},

	refreshStatus: function () {
		var self = this;
		return fs.exec('/usr/libexec/awg-split/status.sh', []).then(function (res) {
			var s = null;
			try { s = JSON.parse((res.stdout || '').trim()); } catch (e) { s = null; }
			self.status = s;
			self.updateDnsState();
			if (!s) {
				self.setCount.textContent = '';
				return;
			}
			if (!s.running) {
				self.setCount.textContent = _('The routing engine is not running.');
				return;
			}
			if (!s.rules) {
				self.setCount.textContent = '';
				return;
			}
			/* Only claim "routed" when pbr actually installed the policy; the
			 * saved list alone is not traffic. */
			self.setCount.textContent = s.applied
				? _('%d destinations routed').format(s.rules)
				: _('The routing policy is saved, but the routing engine has not applied it.');
		}).catch(function () {});
	},


	/* A tunnel added or removed since the page was drawn must show up in the
	 * egress order without a manual reload. The UI order is kept, new tunnels
	 * are appended, and names that no longer exist are dropped. */
	syncVia: function () {
		var self = this;
		var names = awgIfaces().map(function (s) { return s['.name']; });
		var order = (this.viaOrder || []).filter(function (n) {
			return names.indexOf(n) >= 0;
		});
		names.forEach(function (n) {
			if (order.indexOf(n) < 0)
				order.push(n);
		});
		this.viaOrder = order;
		if (this.viaBox)
			this.renderVia();
	},

	reload: function (force) {
		var self = this;
		// uci.load() serves from a cache after the first call, so a new section
		// written by the helper script is invisible until the cache is dropped.
		// awgsplit matters as much as network here: the DNS line of a connection
		// lives in dns_<iface>, and Add writes it while the page is open.
		uci.unload('network');
		uci.unload('awgsplit');
		return Promise.all([
			uci.load('network'),
			uci.load('awgsplit').catch(function () {})
		]).then(function () {
			self.syncVia();
			return self.refresh(force);
		});
	},



	toggle: function (name, wasUp, btn) {
		var self = this;
		if (btn)
			btn.disabled = true;
		/* link.sh, not ifdown/ifup directly: a manual disconnect leaves a
		 * marker so the watchdog's recovery loop does not reconnect the tunnel
		 * the user just took down. */
		return fs.exec('/usr/libexec/awg-split/link.sh',
			[ '--name', name, wasUp ? '--down' : '--up' ])
			.then(function (res) {
				if (res.code !== 0)
					throw new Error((res.stderr || res.stdout || '').trim() ||
						_('the helper exited with code %d').format(res.code));
				return self.reload();
			})
			.catch(function (err) {
				/* connect/disconnect used to swallow failures: the row simply
				 * kept its old state and the user had nothing to act on. */
				if (btn && btn.parentNode)
					btn.disabled = false;
				ui.addNotification(null, E('p', {}, [
					_('Could not change the connection: %s')
						.format(err && err.message || err)
				]), 'danger');
			});
	},

	/* Same reload path as the Connect button: the row's dot and the "not
	 * started at boot" hint both come from data that reload() refreshes. */
	setAuto: function (name, on) {
		var self = this;
		return fs.exec('/usr/libexec/awg-split/boot.sh',
			[ '--name', name, on ? '--on' : '--off' ])
			.then(function (res) {
				if (res.code !== 0)
					throw new Error((res.stderr || res.stdout || '').trim() ||
						_('the helper exited with code %d').format(res.code));
				return self.reload();
			})
			.catch(function (err) {
				ui.addNotification(null, E('p', {}, [
					_('Could not change the boot setting: %s')
						.format(err && err.message || err)
				]), 'danger');
				return self.reload();
			});
	},

	diagnose: function (name) {
		var self = this;
		return fs.exec('/usr/libexec/awg-split/diag.sh', [ name ]).then(function (res) {
			var facts = {};
			(res.stdout || '').split('\n').forEach(function (line) {
				var i = line.indexOf('=');
				if (i > 0)
					facts[line.substring(0, i)] = line.substring(i + 1);
			});

			var verdict = self.explain(facts);
			var body = E('div', {}, [
				E('p', { 'class': 'awg-diag-heading' }, [ verdict.heading ]),
				E('p', {}, [ verdict.advice ]),
				E('details', {}, [
					E('summary', {}, [ _('What the router reports') ]),
					E('pre', { 'class': 'awg-diag-raw' }, [ self.diagRaw(facts) ])
				])
			]);

			ui.showModal(_('Diagnosis: %s').format(name), [
				body,
				E('div', { 'class': 'right' }, [
					E('button', { 'class': 'btn cbi-button', 'click': ui.hideModal }, [ _('Close') ])
				])
			]);
		}).catch(function (err) {
			ui.addNotification(null, E('p', {}, [
				_('Could not run the diagnosis: %s').format(err && err.message || err)
			]), 'danger');
		});
	},

	/* Turn the facts into the one sentence a user can act on. Every branch names
	 * a cause and the next step; none of them says "check the logs". */
	explain: function (f) {
		var age = parseInt(f.age, 10);
		var rx = parseInt(f.rx, 10) || 0;
		var tx = parseInt(f.tx, 10) || 0;
		var ep = (f.endpoint_host || '?') + ':' + (f.endpoint_port || '?');
		var lastLog = (f.log || '').split('|').filter(function (x) {
			return x.trim().length > 0;
		}).slice(-1)[0] || '';

		switch (f.code) {
		case 'ok':
			return {
				heading: _('This connection is working.'),
				advice: _('Last successful exchange %s. Sent %s, received %s.')
					.format(humanAge(age), humanBytes(tx), humanBytes(rx))
			};
		case 'no-reply':
			return {
				heading: _('Sending, but the server does not answer.'),
				advice: _('The router sent %s to %s and got nothing back. The usual causes are a wrong server key or different obfuscation settings on the two sides. If the server changed recently, paste the link again; if nothing changed, the server may be down.')
					.format(humanBytes(tx), ep)
			};
		case 'no-send':
			return {
				heading: _('Nothing is being sent.'),
				advice: _('%s resolved, but no packet left the router. Check that the server is reachable and that UDP port %s is not blocked by your provider.')
					.format(ep, f.endpoint_port || '?')
			};
		case 'no-endpoint':
			return {
				heading: _('The server name does not resolve.'),
				advice: _('%s could not be looked up. If the name is right, this router has no working DNS at the moment - check the internet connection.')
					.format(f.endpoint_host || '?')
			};
		case 'iface-down':
			return {
				heading: _('The connection is not up.'),
				advice: _('The interface exists but never came up. Press Connect once; if it stays like this the settings were probably rejected. The router reports: %s')
					.format(lastLog || _('nothing specific'))
			};
		case 'bad-config':
			return {
				heading: _('The router rejected the settings.'),
				advice: _('The router reports: %s')
					.format(lastLog || _('no detail'))
			};
		case 'no-iface':
			return {
				heading: _('That connection no longer exists.'),
				advice: _('Reload the page; it was removed somewhere else.')
			};
		default:
			return {
				heading: _('No clear cause yet.'),
				advice: _('The connection is up but has not completed an exchange. Wait a minute and run this again; if it does not change, the details below are what to send when asking for help.')
			};
		}
	},

	diagRaw: function (f) {
		var lines = [];
		[ 'iface', 'up', 'age', 'rx', 'tx', 'endpoint_host', 'endpoint_port', 'resolved' ]
			.forEach(function (k) {
				if (f[k] !== undefined && f[k] !== '')
					lines.push(k + ': ' + f[k]);
			});
		var log = (f.log || '').split('|').filter(function (x) { return x.trim().length > 0; });
		if (log.length) {
			lines.push('');
			lines.push(_('Recent log:'));
			log.forEach(function (l) { lines.push(l); });
		}
		return lines.join('\n');
	},


	showDetails: function (name, forceOpen) {
		var self = this;
		var box = document.getElementById('awg-details-' + name);
		if (!box)
			return;

		var open = (forceOpen === true) ? true : box.style.display === 'none';
		if (!open) {
			box.style.display = 'none';
			this.openDetails[name] = false;
			return;
		}

		var iface = uci.sections('network', 'interface').filter(function (s) {
			return s['.name'] === name;
		})[0] || {};
		var peer = peerSectionOf(name) || {};

		var rows = [
			[ _('Server'), (peer.endpoint_host || '?') + ':' + (peer.endpoint_port || '') ],
			[ _('Address'), listOf(iface.addresses).join(', ') || '—' ],
			[ _('DNS'), listOf(uci.get('awgsplit', 'dns_' + name, 'server')).join(', ') || '—' ],
			[ _('Private key'), maskKey(iface.private_key) ],
			[ _('Server key'), peer.public_key || '—' ],
			[ _('MTU'), iface.mtu || _('automatic') ],
			[ _('Obfuscation'), [
				iface.awg_jc ? 'Jc ' + iface.awg_jc : '',
				iface.awg_s1 ? 'S1 ' + iface.awg_s1 : '',
				iface.awg_h1 ? 'H1 ' + iface.awg_h1 : '',
				iface.awg_random_trailers === '1' ? _('random trailers') : '',
				iface.awg_disable_cookies === '1' ? _('cookies off') : ''
			].filter(function (x) { return x; }).join(' · ') || '—' ]
		];
		/* How often the watchdog has had to bring this tunnel back. A server
		 * that needs a restart every few minutes is a different problem from
		 * one that dropped once, and the row cannot say that. */
		var restarted = mapOf(this.status && this.status.restarts)[name];
		if (restarted)
			rows.push([ _('Restarts'), restarted ]);

		while (box.firstChild)
			box.removeChild(box.firstChild);
		rows.forEach(function (r) {
			box.appendChild(E('div', { 'class': 'awg-detail-row' }, [
				E('span', { 'class': 'awg-detail-label' }, [ r[0] ]),
				E('code', {}, [ String(r[1]) ])
			]));
		});
		/* The row shows awg0/awg1; a display label makes two servers tell
		 * themselves apart without renaming anything UCI or pbr rely on. */
		var nameInput = E('input', {
			'type': 'text',
			'class': 'cbi-input-text',
			'value': iface.description || '',
			'placeholder': name,
			'maxlength': 40
		});
		var btnName = E('button', {
			'class': 'cbi-button cbi-button-neutral'
		}, [ _('Save') ]);
		btnName.addEventListener('click', function () {
			self.setLabel(name, nameInput.value, btnName);
		});
		box.appendChild(E('div', { 'class': 'awg-rename' }, [
			E('span', { 'class': 'awg-detail-label' }, [ _('Name') ]),
			nameInput, btnName
		]));

		/* A bare link to the interface page was the one thing on this page that
		 * jumped somewhere with different rules (staged changes, Save & Apply,
		 * the protocol itself editable). The button now opens a short
		 * explanation first, so leaving the page is a deliberate step. */
		var btnAdvanced = E('button', {
			'class': 'cbi-button cbi-button-neutral'
		}, [ _('Advanced settings') ]);
		btnAdvanced.addEventListener('click', function () { self.showAdvanced(name); });
		var btnExport = E('button', {
			'class': 'cbi-button cbi-button-neutral'
		}, [ _('Download configuration') ]);
		btnExport.addEventListener('click', function () { self.downloadConfig(name); });
		box.appendChild(E('div', { 'class': 'awg-advanced' }, [ btnExport, btnAdvanced ]));

		/* The switch behind netifd's 'auto' option. Off writes auto=0 and takes
		 * the tunnel down now, because the option only decides what happens at
		 * the next boot - leaving it up would make the switch look ignored. */
		var cb = E('input', { 'type': 'checkbox' });
		cb.checked = autoOn(iface);
		cb.addEventListener('change', function () {
			cb.disabled = true;
			self.setAuto(name, cb.checked);
		});
		box.appendChild(E('div', { 'class': 'awg-auto' }, [
			E('label', { 'class': 'awg-mode' }, [
				cb, ' ', _('Connect when the router boots')
			]),
			E('div', { 'class': 'awg-route-note' }, [
				_('Off means the tunnel stays down after a reboot until you press Connect.')
			])
		]));

		/* Removing is a destructive action, so it lives at the bottom of the
		 * fold rather than next to Connect on the row (WG Tunnel keeps delete
		 * one level in for the same reason). While the interface is up it is
		 * disabled: the tunnel has to be taken down first, and the note says
		 * so instead of leaving a dead button unexplained. */
		var st = dumpOf(this.dump, name);
		var isUp = !!(st && st.up);
		var btnRemove = E('button', {
			'class': 'cbi-button cbi-button-remove',
			'title': isUp ? _('Disconnect this connection before removing it.') : _('Remove')
		}, [ _('Remove') ]);
		btnRemove.disabled = isUp;
		btnRemove.addEventListener('click', function () { self.remove(name); });
		box.appendChild(E('div', { 'class': 'awg-danger' }, [
			btnRemove,
			isUp ? E('div', { 'class': 'awg-danger-note' }, [
				_('Disconnect this connection before removing it.')
			]) : ''
		]));
		box.style.display = '';
		this.openDetails[name] = true;
	},

	showAdvanced: function (name) {
		var open = function () {
			ui.hideModal();
			location.href = L.url('admin/network/network', name);
		};
		var cancel = E('button', { 'class': 'btn cbi-button' }, [ _('Cancel') ]);
		cancel.addEventListener('click', ui.hideModal);
		var go = E('button', { 'class': 'btn cbi-button cbi-button-action' },
			[ _('Open the interface page') ]);
		go.addEventListener('click', open);

		ui.showModal(_('Advanced settings'), [
			E('p', {}, [
				_('The rest of the connection settings live on the router\'s standard interface page. That page is a separate form with its own Save & Apply, and changing the protocol or deleting the connection there leaves split routing pointing at nothing.')
			]),
			E('div', { 'class': 'right' }, [ cancel, ' ', go ])
		]);
	},

	setLabel: function (name, value, btn) {
		var self = this;
		var label = String(value || '').replace(/[\r\n]+/g, ' ').trim();
		if (btn)
			btn.disabled = true;
		return fs.exec('/usr/libexec/awg-split/label.sh',
			[ '--name', name, '--label', label ])
			.then(function (res) {
				if (res.code !== 0)
					throw new Error((res.stderr || res.stdout || '').trim() ||
						_('the helper exited with code %d').format(res.code));
				return self.reload(true);
			})
			.catch(function (err) {
				ui.addNotification(null, E('p', {}, [
					_('Could not apply: %s').format(err && err.message || err)
				]), 'danger');
			})
			.then(function () {
				if (btn && btn.parentNode)
					btn.disabled = false;
			});
	},

	/* Rebuild the same .conf shape the user pasted, from UCI. The private key
	 * is included on purpose: the download is what makes a tunnel portable. */
	downloadConfig: function (name) {
		var iface = uci.sections('network', 'interface').filter(function (s) {
			return s['.name'] === name;
		})[0] || {};
		var peer = peerSectionOf(name) || {};
		var lines = [ '[Interface]',
			'PrivateKey = ' + (iface.private_key || '') ];

		var addrs = listOf(iface.addresses);
		if (addrs.length)
			lines.push('Address = ' + addrs.join(', '));
		if (iface.mtu)
			lines.push('MTU = ' + iface.mtu);
		/* The pasted file's DNS line, kept so the download is a complete
		 * configuration and not one that loses the resolver. */
		var dnsServers = listOf(uci.get('awgsplit', 'dns_' + name, 'server'));
		if (dnsServers.length)
			lines.push('DNS = ' + dnsServers.join(', '));

		var awgMap = {
			awg_jc: 'Jc', awg_jmin: 'Jmin', awg_jmax: 'Jmax',
			awg_s1: 'S1', awg_s2: 'S2', awg_s3: 'S3', awg_s4: 'S4',
			awg_h1: 'H1', awg_h2: 'H2', awg_h3: 'H3', awg_h4: 'H4',
			awg_i1: 'I1', awg_i2: 'I2', awg_i3: 'I3', awg_i4: 'I4', awg_i5: 'I5',
			awg_header_protection_key: 'HeaderProtectionKey',
			awg_content_padding_addition: 'ContentPaddingAddition',
			awg_rekey_after_time: 'RekeyAfterTime',
			awg_rekey_timeout: 'RekeyTimeout',
			awg_reject_after_time: 'RejectAfterTime',
			awg_keepalive_timeout: 'KeepaliveTimeout',
			awg_max_handshake_attempts: 'MaxHandshakeAttempts',
			awg_random_trailers: 'RandomTrailers',
			awg_disable_cookies: 'DisableCookies'
		};
		Object.keys(awgMap).forEach(function (k) {
			if (iface[k] !== undefined && iface[k] !== '')
				lines.push(awgMap[k] + ' = ' + iface[k]);
		});

		lines.push('', '[Peer]');
		lines.push('PublicKey = ' + (peer.public_key || ''));
		if (peer.preshared_key)
			lines.push('PresharedKey = ' + peer.preshared_key);
		lines.push('Endpoint = ' + (peer.endpoint_host || '') + ':' +
			(peer.endpoint_port || '51820'));
		lines.push('AllowedIPs = ' + (listOf(peer.allowed_ips).join(', ') ||
			'0.0.0.0/0'));
		if (peer.persistent_keepalive)
			lines.push('PersistentKeepalive = ' + peer.persistent_keepalive);

		var blob = new Blob([ lines.join('\n') + '\n' ], { 'type': 'text/plain' });
		var url = URL.createObjectURL(blob);
		var a = E('a', { 'href': url, 'download': name + '.conf' });
		document.body.appendChild(a);
		a.click();
		document.body.removeChild(a);
		setTimeout(function () { URL.revokeObjectURL(url); }, 1000);
	},

	remove: function (name) {
		var self = this;
		var st = dumpOf(this.dump, name);
		if (st && st.up) {
			/* The fold button is disabled while the interface is up; this
			 * catches a click on a view that was rendered a second earlier. */
			ui.addNotification(null, E('p', {}, [
				_('Disconnect this connection before removing it.')
			]), 'warning');
			return self.reload(true);
		}

		var text = _('Remove %s? The interface, its keys and its peer are deleted, and the tunnel stops. The split list is kept.')
			.format(name);

		if (!confirm(text))
			return Promise.resolve();

		return fs.exec('/usr/libexec/awg-split/remove.sh', [ name ])
			.then(function (res) {
				if (res.code !== 0)
					throw new Error((res.stderr || res.stdout || '').trim() ||
						_('the helper exited with code %d').format(res.code));
				return self.reload();
			})
			.catch(function (err) {
				ui.addNotification(null, E('p', {}, [
					_('Could not remove %s: %s').format(name, err && err.message || err)
				]), 'danger');
			});
	}
});
