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
	'.awg-row{padding:10px 0;border-bottom:1px solid var(--border-color-low,rgba(128,128,128,.25))}',
	'.awg-row-head{display:flex;align-items:center;gap:8px;flex-wrap:wrap}',
	'.awg-dot{font-size:15px;line-height:1}',
	'.awg-dot-up{color:var(--success-color-high,#2e7d32)}',
	'.awg-dot-wait{color:var(--warn-color-high,#ef6c00)}',
	'.awg-dot-down{color:var(--error-color-high,#c62828)}',
	'.awg-state{flex:1;min-width:12em}',
	'.awg-traffic{opacity:.6;font-variant-numeric:tabular-nums;font-size:.9em}',
	'.awg-row-actions{margin-top:8px;display:flex;gap:6px;flex-wrap:wrap}',
	'.awg-paste{width:100%;box-sizing:border-box;font-family:var(--font-mono,monospace);font-size:.9em}',
	'.awg-paste-actions{margin-top:6px}',
	'.awg-modes{display:flex;gap:16px;flex-wrap:wrap;margin:8px 0}',
	'.awg-mode{display:flex;align-items:center;gap:6px;cursor:pointer}',
	'.awg-summary{display:flex;align-items:center;gap:10px;flex-wrap:wrap;margin-top:6px}',
	'.awg-summary-text,.awg-setcount,.awg-route-note,.awg-via-label{opacity:.75;font-size:.9em}',
	'.awg-setcount{margin-top:6px}',
	'.awg-route-note{margin-top:4px}',
	'.awg-via-label{margin-top:10px}',
	'.awg-via{margin:4px 0}',
	'.awg-via-row{display:flex;align-items:center;gap:8px;margin:2px 0}',
	'.awg-via-index{opacity:.55;min-width:1.6em}',
	'.awg-via-btn{padding:2px 8px;line-height:1}',
	'.awg-failopen{margin-top:10px}',
	'.awg-error{color:var(--error-color-high,#c62828);margin-top:4px}',
	'.awg-warning{color:var(--warn-color-high,#ef6c00);margin-top:4px}',
	'.awg-ok{color:var(--success-color-high,#2e7d32);margin-top:4px}',
	'.awg-details{margin-top:8px;padding-top:8px;border-top:1px solid var(--border-color-low,rgba(128,128,128,.25))}',
	'.awg-advanced{margin-top:10px;padding-top:10px;border-top:1px solid var(--border-color-low,rgba(128,128,128,.25))}',
	'.awg-auto{margin-top:12px}',
	'.awg-detail-row{display:flex;gap:8px;margin:2px 0;flex-wrap:wrap}',
	'.awg-detail-label{opacity:.7;min-width:8em}',
	'.awg-diag-heading{font-weight:bold;font-size:1.1em;margin:0 0 6px}',
	'.awg-diag-raw{white-space:pre-wrap;font-size:.85em;max-height:40vh;overflow:auto}',
	'@media(max-width:480px){.awg-row-actions .cbi-button{flex:1 1 45%}}'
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

/* netifd's default for 'auto' is yes, so a missing option means "on" - an older
 * tunnel, created before the page wrote the option, keeps starting at boot. */
function autoOn(iface) {
	return !iface || iface.auto !== '0';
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
		var list = E('div', { 'id': 'awg-tunnels' }, []);
		var empty = E('div', { 'class': 'cbi-section', 'id': 'awg-empty' }, [
			E('h3', {}, [ _('No connection yet') ]),
			E('p', {}, [ _('Paste your vpn:// link below and press Add. Copy it from AmneziaVPN with "Share" - no other setting is needed.') ])
		]);
		var paste = this.renderPaste();
		var split = this.renderSplit();
		var failover = this.renderFailover();

		var root = E('div', { 'class': 'cbi-map' }, [
			E('style', {}, [ STYLE ]),
			E('h2', {}, [ _('AmneziaWG') ]),
			E('div', { 'class': 'cbi-map-descr' }, [
				_('One page for the connection, what goes through it, and what happens when it drops.')
			]),
			list,
			empty,
			paste,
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
	refresh: function () {
		var self = this;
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
		if (!up) {
			dotClass = 'awg-dot-down';
			state = _('Not connected');
		}
		else if (age < 0) {
			dotClass = 'awg-dot-wait';
			state = _('Connecting…');
		}
		else {
			dotClass = 'awg-dot-up';
			state = _('Connected') + (age >= 0 ? ' · ' + _('last success %s').format(humanAge(age)) : '');
		}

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
		var showDiag = !(up && age >= 0);

		var btnRemove = E('button', {
			'class': 'cbi-button cbi-button-remove'
		}, [ _('Remove') ]);
		btnRemove.addEventListener('click', function () { self.remove(name); });

		return E('div', { 'class': 'awg-row' }, [
			E('div', { 'class': 'awg-row-head' }, [
				E('span', { 'class': 'awg-dot ' + dotClass }, [ '\u25cf' ]),
				E('strong', {}, [ name ]),
				E('span', { 'class': 'awg-state' }, [
					state + (autoOn(s) ? '' : ' · ' + _('not started at boot'))
				]),
				E('span', { 'class': 'awg-traffic' }, [
					f.rx || f.tx ? '↓ ' + humanBytes(f.rx) + '  ↑ ' + humanBytes(f.tx) : ''
				])
			]),
			E('div', { 'class': 'awg-row-actions' }, [
				btnConnect, btnDetails, showDiag ? btnDiag : '', btnRemove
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

		this.pasteBody = E('div', { 'style': hasAny ? 'display:none' : '' }, [
			this.pasteBox,
			E('div', { 'class': 'awg-paste-actions' }, [ this.addButton ]),
			this.feedback
		]);

		/* Once there is a connection on the page the empty paste box is just a
		 * wall of blank space; collapse it behind a button until it is wanted. */
		this.pasteToggle = E('button', {
			'class': 'cbi-button cbi-button-add'
		}, [ hasAny ? _('Add another connection') : _('Add a connection') ]);
		this.pasteToggle.addEventListener('click', function () {
			var hidden = self.pasteBody.style.display === 'none';
			self.pasteBody.style.display = hidden ? '' : 'none';
			if (hidden)
				self.pasteBox.focus();
		});

		return E('div', { 'class': 'cbi-section' }, [
			this.pasteToggle,
			this.pasteBody
		]);
	},

	showFeedback: function (parsed, okText) {
		var self = this;
		while (this.feedback.firstChild)
			this.feedback.removeChild(this.feedback.firstChild);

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

	addTunnel: function () {
		var self = this;
		var parsed = awgimport.parseAny(this.pasteBox.value);

		if (parsed.errors && parsed.errors.length) {
			this.showFeedback(parsed);
			this.pasteBox.focus();
			return Promise.resolve();
		}

		var name = nextName();

		// The commit happens in a shell script on the router. rpcd's uci apply
		// answers "No data received" on this image (the frontend changes never
		// reach /tmp/.uci), and the script is also the only place that knows the
		// wg-quick -> UCI name mapping.
		var args = [ '--name', name, '--private-key', parsed.private_key ];

		if (parsed.mtu)
			args.push('--mtu', parsed.mtu);
		parsed.addresses.forEach(function (a) { args.push('--address', a); });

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
				self.pasteBox.value = '';
				self.showFeedback({ warnings: parsed.warnings || [] },
					_('%s was added and is connecting.').format(name));
				return self.reload();
			})
			.catch(function (err) {
				self.showFeedback({ errors: [{ message:
					_('The router rejected the change: %s').format(err && err.message || err) }] });
			})
			.then(function () { self.addButton.disabled = false; });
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
		this.destFeedback = E('div', { 'class': 'awg-feedback' });
		this.setCount = E('div', { 'class': 'awg-setcount' });
		this.modeNote = E('div', { 'class': 'awg-route-note' }, [
			_('Every destination goes through the tunnel; the list is kept for split mode.')
		]);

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
		var syncMode = function () {
			var global = self.modeGlobal.checked;
			self.destBox.disabled = global;
			self.modeNote.style.display = global ? '' : 'none';
		};
		this.modeGlobal.addEventListener('change', syncMode);
		this.modeSplit.addEventListener('change', syncMode);
		syncMode();

		var onInput = function () { self.previewDest(); };
		this.destBox.addEventListener('input', onInput);
		this.destBox.addEventListener('change', onInput);

		this.previewDest();
		this.refreshStatus();

		return E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, [ _('Split routing') ]),
			E('div', { 'class': 'awg-modes' }, [
				E('label', { 'class': 'awg-mode' }, [ this.modeGlobal, ' ',
					_('All traffic through the VPN') ]),
				E('label', { 'class': 'awg-mode' }, [ this.modeSplit, ' ',
					_('Only the destinations below') ])
			]),
			this.modeNote,
			this.destBox,
			E('div', { 'class': 'awg-summary' }, [ this.destSummary, this.applyBtn ]),
			this.destFeedback,
			this.setCount
		]);
	},

	/* Failover is its own section: the egress order and the fail-open choice are
	 * about what happens when a tunnel dies, which is a different question from
	 * what goes through it. Its Apply only touches those two settings, so a
	 * change here never rewrites the split list. */
	renderFailover: function () {
		var self = this;

		this.viaOrder = this.viaFromUci();
		this.viaBox = E('div', { 'class': 'awg-via' });
		this.renderVia();

		this.failOpen = E('input', { 'type': 'checkbox' });
		this.failOpen.checked = uci.get('awgsplit', 'main', 'fail_open') === '1';

		this.failoverNote = E('div', { 'class': 'awg-route-note' });
		this.failoverApply = E('button', { 'class': 'cbi-button cbi-button-apply' }, [ _('Apply failover settings') ]);
		this.failoverApply.addEventListener('click', function () { self.applyFailover(); });

		this.updateFailoverNote();
		this.failoverApply.disabled = this.viaOrder.length === 0;

		return E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, [ _('Failover') ]),
			E('div', { 'class': 'cbi-map-descr' }, [
				_('Which connection carries the traffic, and what happens when none of them work.')
			]),
			this.failoverNote,
			E('div', { 'class': 'awg-via-label' }, [ _('Egress order') ]),
			this.viaBox,
			E('label', { 'class': 'awg-mode awg-failopen' }, [ this.failOpen, ' ',
				_('If every connection fails, let traffic use the normal internet connection (not recommended)') ]),
			E('div', { 'class': 'awg-summary' }, [ this.failoverApply ])
		]);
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
			return Promise.resolve();
		}
		this.failoverApply.disabled = true;
		return fs.exec('/usr/libexec/awg-split/set-egress.sh', [
			'--via', this.viaOrder.join(' '),
			'--fail-open', this.failOpen.checked ? '1' : '0'
		]).then(function (res) {
			if (res.code !== 0)
				throw new Error((res.stderr || res.stdout || '').trim() ||
					_('the helper exited with code %d').format(res.code));
			return self.reload();
		}).catch(function (err) {
			ui.addNotification(null, E('p', {}, [
				_('Could not apply: %s').format(err && err.message || err)
			]), 'danger');
		}).then(function () { self.failoverApply.disabled = false; });
	},

	updateFailoverNote: function () {
		if (!this.failoverNote)
			return;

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

		if (String(enabled) !== '1') {
			this.failoverNote.textContent = uci.get('awgsplit', 'main', 'fail_open') === '1'
				? _('No tunnel is up right now; traffic is using the normal internet connection.')
				: _('No tunnel is up right now; the listed destinations are blocked.');
		}
		else {
			this.failoverNote.textContent = _('Currently using %s.').format(activeList.join(', '));
		}
	},

	viaFromUci: function () {
		var names = awgIfaces().map(function (s) { return s['.name']; });
		var saved = uci.get('awgsplit', 'rules', 'via');
		var order = saved ? String(saved).split(/\s+/).filter(function (n) {
			return n.length > 0;
		}) : [];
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
				_('Add a connection to choose an egress.')
			]));
			return;
		}

		this.viaOrder.forEach(function (name, idx) {
			var up = E('button', { 'class': 'cbi-button cbi-button-neutral awg-via-btn' }, [ '▲' ]);
			var down = E('button', { 'class': 'cbi-button cbi-button-neutral awg-via-btn' }, [ '▼' ]);
			up.disabled = idx === 0;
			down.disabled = idx === self.viaOrder.length - 1;
			up.addEventListener('click', function () { self.moveVia(idx, -1); });
			down.addEventListener('click', function () { self.moveVia(idx, 1); });

			self.viaBox.appendChild(E('div', { 'class': 'awg-via-row' }, [
				E('span', { 'class': 'awg-via-index' }, [ String(idx + 1) + '.' ]),
				E('strong', {}, [ name ]),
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

		this.destSummary.textContent = dests.summary(parsed) || _('no destinations yet');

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
	},

	applySplit: function () {
		var self = this;
		var ifaces = awgIfaces();

		if (ifaces.length === 0) {
			ui.addNotification(null, E('p', {}, [
				_('Add a connection first: split routing needs a tunnel to send traffic to.')
			]), 'warning');
			return Promise.resolve();
		}

		var parsed = this.pending || dests.parseList(this.destBox.value);
		var mode = this.modeGlobal.checked ? 'global' : 'split';

		/* Unreadable lines are shown next to the box and left out; the rest is
		 * still applied. That is the point of "a paste never fails as a whole". */
		var args = [
			'--iface', ifaces[0]['.name'],
			'--mode', mode,
			'--v4', parsed.v4.join('\n'),
			'--v6', parsed.v6.join('\n')
		];

		this.applyBtn.disabled = true;
		return fs.exec('/usr/libexec/awg-split/apply.sh', args)
			.then(function (res) {
				if (res.code !== 0)
					throw new Error((res.stderr || res.stdout || '').trim() ||
						_('the helper exited with code %d').format(res.code));
				uci.unload('awgsplit');
				return uci.load('awgsplit').catch(function () {});
			})
			.then(function () { return self.refreshStatus(); })
			.catch(function (err) {
				ui.addNotification(null, E('p', {}, [
					_('Could not apply: %s').format(err && err.message || err)
				]), 'danger');
			})
			.then(function () { self.applyBtn.disabled = false; });
	},

	refreshStatus: function () {
		var self = this;
		return fs.exec('/usr/libexec/awg-split/status.sh', []).then(function (res) {
			var s = null;
			try { s = JSON.parse((res.stdout || '').trim()); } catch (e) { s = null; }
			if (!s) {
				self.setCount.textContent = '';
				return;
			}
			if (!s.running) {
				self.setCount.textContent = _('The routing engine is not running.');
				return;
			}
			self.setCount.textContent = s.rules > 0
				? _('%d rules active').format(s.rules)
				: '';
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
		if (this.failoverApply)
			this.failoverApply.disabled = order.length === 0;
	},

	reload: function () {
		var self = this;
		// uci.load() serves from a cache after the first call, so a new section
		// written by the helper script is invisible until the cache is dropped.
		uci.unload('network');
		return uci.load('network')
			.then(function () {
				self.syncVia();
				return self.refresh();
			});
	},



	toggle: function (name, wasUp, btn) {
		var self = this;
		if (btn)
			btn.disabled = true;
		return fs.exec(wasUp ? '/sbin/ifdown' : '/sbin/ifup', [ name ])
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
			[ _('Address'), (iface.addresses || []).join(', ') || '—' ],
			[ _('Private key'), maskKey(iface.private_key) ],
			[ _('Server key'), maskKey(peer.public_key) ],
			[ _('MTU'), iface.mtu || _('automatic') ],
			[ _('Obfuscation'), [
				iface.awg_jc ? 'Jc ' + iface.awg_jc : '',
				iface.awg_s1 ? 'S1 ' + iface.awg_s1 : '',
				iface.awg_h1 ? 'H1 ' + iface.awg_h1 : '',
				iface.awg_random_trailers === '1' ? _('random trailers') : '',
				iface.awg_disable_cookies === '1' ? _('cookies off') : ''
			].filter(function (x) { return x; }).join(' · ') || '—' ]
		];

		while (box.firstChild)
			box.removeChild(box.firstChild);
		rows.forEach(function (r) {
			box.appendChild(E('div', { 'class': 'awg-detail-row' }, [
				E('span', { 'class': 'awg-detail-label' }, [ r[0] ]),
				E('code', {}, [ String(r[1]) ])
			]));
		});
		/* A bare link to the interface page was the one thing on this page that
		 * jumped somewhere with different rules (staged changes, Save & Apply,
		 * the protocol itself editable). The button now opens a short
		 * explanation first, so leaving the page is a deliberate step. */
		var btnAdvanced = E('button', {
			'class': 'cbi-button cbi-button-neutral'
		}, [ _('Advanced settings') ]);
		btnAdvanced.addEventListener('click', function () { self.showAdvanced(name); });
		box.appendChild(E('div', { 'class': 'awg-advanced' }, [ btnAdvanced ]));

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

	remove: function (name) {
		var self = this;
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
