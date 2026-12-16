'use strict';
'require view';
'require rpc';
'require ui';
'require dom';

/*
 * Compose 编排（LuCI JS / ucode 版）
 *
 * 界面仿飞牛 fnOS 的「编排」页：
 *   - 卡片式项目列表，一眼看到运行状态与服务
 *   - 新建项目：输入脚本 + 选择保存位置（可从目录树里挑）
 *   - 上传已有的 compose 脚本，落到指定位置
 *   - 每个项目可 构建 / 启动 / 停止 / 重启 / 清理 / 删除 / 编辑 / 看日志
 *
 * 所有耗时动作都由后端 compose-job.sh 在后台跑，这里只轮询日志，
 * 避免 ubus 超时。
 */

// 注意：LuCI 的 rpc.declare 一旦写了 expect，就只会返回 expect 里的那个子字段，
// 而不是整个响应对象（见 /www/luci-static/resources/rpc.js 的 handleCallReply）。
// 这里需要完整对象，所以不能用 expect。
var callStatus = rpc.declare({ object: 'dockerman.compose', method: 'status' });
var callList = rpc.declare({ object: 'dockerman.compose', method: 'list' });
var callRead = rpc.declare({ object: 'dockerman.compose', method: 'read', params: [ 'dir', 'file' ] });
var callSave = rpc.declare({ object: 'dockerman.compose', method: 'save', params: [ 'dir', 'file', 'content' ] });
var callAction = rpc.declare({ object: 'dockerman.compose', method: 'action', params: [ 'dir', 'action' ] });
var callJob = rpc.declare({ object: 'dockerman.compose', method: 'job', params: [ 'dir', 'offset' ] });
var callRemove = rpc.declare({ object: 'dockerman.compose', method: 'remove', params: [ 'dir', 'rmdir' ] });
var callBrowse = rpc.declare({ object: 'dockerman.compose', method: 'browse', params: [ 'path' ] });
var callRootAdd = rpc.declare({ object: 'dockerman.compose', method: 'root_add', params: [ 'path' ] });
var callRootRemove = rpc.declare({ object: 'dockerman.compose', method: 'root_remove', params: [ 'path' ] });

var FILE_NAMES = [ 'compose.yaml', 'compose.yml', 'docker-compose.yaml', 'docker-compose.yml' ];

var STATE_LABEL = {
	running: '运行中',
	exited: '已停止',
	stopped: '未启动'
};

var SAMPLE = [
	'services:',
	'  web:',
	'    image: nginx:alpine',
	'    container_name: web',
	'    restart: unless-stopped',
	'    ports:',
	'      - "8080:80"',
	'    volumes:',
	'      - ./html:/usr/share/nginx/html',
	''
].join('\n');

// LuCI 的 ui.createHandlerFn 在不同版本签名略有差异，这里直接用普通闭包
function h(fn) {
	return fn;
}

function toast(msg, kind) {
	ui.addNotification(null, E('p', {}, msg), kind || 'info');
}

function errText(r) {
	if (!r) return '无响应';
	if (r.error) return r.error;
	if (r.body && r.body.error) return r.body.error;
	return '未知错误';
}

function fmtSize(n) {
	if (n == null) return '-';
	if (n < 1024) return '%d B'.format(n);
	if (n < 1024 * 1024) return '%.1f KB'.format(n / 1024);
	return '%.1f MB'.format(n / 1048576);
}

function fmtTime(t) {
	if (!t) return '-';
	var d = new Date(t * 1000);
	function p(n) { return (n < 10 ? '0' : '') + n; }
	return '%d-%s-%s %s:%s'.format(d.getFullYear(), p(d.getMonth() + 1), p(d.getDate()), p(d.getHours()), p(d.getMinutes()));
}

function joinPath(dir, name) {
	if (!name) return dir;
	dir = (dir || '').replace(/\/+$/, '');
	return dir + '/' + name.replace(/^\/+/, '');
}

return view.extend({
	load: function() {
		// list 已经带回 compose 版本与保存位置，一次 RPC 拿全；
		// 不再并发调 status（省一个 ubus 往返 + 后端少一轮 compose 探测）。
		return callList().then(function(listData) {
			listData = listData || {};
			var status = {
				ok: listData.ok,
				compose: listData.compose,
				compose_version: listData.compose_version,
				roots: listData.roots || []
			};
			return [ status, listData ];
		});
	},

	render: function(data) {
		var self = this;
		var status = data[0] || {};
		var listData = data[1] || {};

		this.status = status;
		this.projects = listData.projects || [];
		this.roots = (listData.roots && listData.roots.length) ? listData.roots : (status.roots || []);

		document.head.appendChild(E('link', {
			rel: 'stylesheet',
			type: 'text/css',
			href: L.resource('dockerman/compose.css')
		}));

		var map = E('div', { 'class': 'cbi-map dc-map' });

		map.appendChild(E('h2', { 'class': 'section-title' }, 'Compose 编排'));
		map.appendChild(E('div', { 'class': 'cbi-map-descr' }, [
			'在这里管理 docker compose 项目：新建或上传编排脚本，选择保存位置，然后一键构建、启动、停止、清理和查看日志。',
			E('br'),
			'文件改动会同步到磁盘，等同于直接编辑项目目录下的 compose 文件。'
		]));

		if (!status.compose) {
			map.appendChild(E('div', { 'class': 'dc-alert dc-alert-warn' }, [
				E('strong', {}, '未检测到 docker compose'),
				E('div', {}, '请先安装 compose 支持（opkg install docker-compose），否则所有编排动作都会失败。')
			]));
		}

		var bar = E('div', { 'class': 'dc-toolbar' }, [
			E('button', { 'class': 'btn cbi-button cbi-button-action important', 'click': h(function() { self.openEditor(null); }) }, [ '＋ 新建项目' ]),
			E('button', { 'class': 'btn cbi-button', 'click': h(function() { self.openUpload(); }) }, [ '⇪ 上传脚本' ]),
			E('button', { 'class': 'btn cbi-button', 'click': h(function() { self.refresh(true); }) }, [ '刷新' ]),
			E('button', { 'class': 'btn cbi-button', 'click': h(function() { self.openRoots(); }) }, [ '保存位置' ])
		]);

		map.appendChild(bar);

		if (status.compose) {
			map.appendChild(E('div', { 'class': 'dc-hint' }, [
				'compose：' + status.compose + (status.compose_version ? (' ' + status.compose_version) : '')
			]));
		}

		this.grid = E('div', { 'class': 'dc-grid' });
		map.appendChild(this.grid);

		this.renderGrid();
		this._sig = this.sigOf();

		this.timer = window.setInterval(function() {
			if (document.hidden) return;
			self.refresh(false);
		}, 8000);

		window.addEventListener('beforeunload', function() {
			if (self.timer) window.clearInterval(self.timer);
		});

		return map;
	},

	/* ---------------------------------------------------------------- 列表渲染 */

	renderGrid: function() {
		var self = this;

		if (!this.projects.length) {
			dom.content(this.grid, [
				E('div', { 'class': 'dc-empty' }, [
					E('div', { 'class': 'dc-empty-title' }, '还没有任何编排项目'),
					E('div', { 'class': 'dc-empty-desc' }, '点「新建项目」写一份 compose 脚本，或「上传脚本」把已有的 compose 文件放进来。'),
					E('button', { 'class': 'btn cbi-button cbi-button-action', 'click': h(function() { self.openEditor(null); }) }, [ '新建第一个项目' ])
				])
			]);
			return;
		}

		var cards = [];
		this.projects.forEach(function(p) {
			cards.push(self.renderCard(p));
		});
		dom.content(this.grid, cards);
	},

	renderCard: function(p) {
		var self = this;
		var state = p.state || 'stopped';
		var busy = p.job && p.job.running;

		var head = E('div', { 'class': 'dc-card-head' }, [
			E('div', { 'class': 'dc-title-wrap' }, [
				E('span', { 'class': 'dc-dot dc-dot-' + state }),
				E('strong', { 'class': 'dc-name' }, p.name),
				E('span', { 'class': 'dc-badge dc-badge-' + state }, STATE_LABEL[state] || state)
			]),
			E('span', { 'class': 'dc-count' }, (p.total ? '%d/%d 服务'.format(p.running || 0, p.total) : '无容器'))
		]);

		var pathLine = E('div', { 'class': 'dc-path', 'title': p.dir }, [
			p.dir,
			p.editable ? null : E('span', { 'class': 'dc-tag' }, '只读')
		]);

		var svc = E('div', { 'class': 'dc-services' });
		if (p.services && p.services.length) {
			p.services.forEach(function(s) {
				svc.appendChild(E('span', {
					'class': 'dc-chip' + (s.state == 'running' ? ' dc-chip-up' : ''),
					'title': (s.image || '') + (s.status ? ('\n' + s.status) : '')
				}, [
					E('span', { 'class': 'dc-chip-name' }, s.service || s.name),
					E('span', { 'class': 'dc-chip-state' }, s.state || '')
				]));
			});
		}
		else {
			svc.appendChild(E('span', { 'class': 'dc-muted' }, '尚未创建容器'));
		}

		var meta = E('div', { 'class': 'dc-meta' }, [
			E('span', {}, '文件：' + (p.files && p.files.length ? p.files.join(', ') : (p.file || '-'))),
			p.size != null ? E('span', {}, '大小：' + fmtSize(p.size)) : null,
			p.mtime ? E('span', {}, '更新：' + fmtTime(p.mtime)) : null
		]);

		var actions = E('div', { 'class': 'dc-actions' });
		if (busy) {
			actions.appendChild(E('span', { 'class': 'dc-running' }, [
				E('span', { 'class': 'dc-spinner' }),
				'任务进行中：' + (p.job.action || '') + '，点「日志」查看'
			]));
			actions.appendChild(E('button', { 'class': 'btn cbi-button', 'click': h(function() { self.openLog(p); }) }, [ '日志' ]));
		}
		else {
			var upBtn = E('button', {
				'class': 'btn cbi-button cbi-button-action',
				'click': h(function() { self.runAction(p, 'up'); })
			}, [ '启动' ]);
			if (!p.editable || state == 'running')
				upBtn.disabled = true;
			actions.appendChild(upBtn);
			actions.appendChild(E('button', {
				'class': 'btn cbi-button',
				'click': h(function() { self.runAction(p, 'stop'); })
			}, [ '停止' ]));
			actions.appendChild(E('button', {
				'class': 'btn cbi-button',
				'click': h(function() { self.runAction(p, 'restart'); })
			}, [ '重启' ]));
			actions.appendChild(E('button', {
				'class': 'btn cbi-button',
				'click': h(function() { self.runAction(p, 'build'); })
			}, [ '构建' ]));
			actions.appendChild(E('button', {
				'class': 'btn cbi-button',
				'click': h(function() { self.runAction(p, 'pull'); })
			}, [ '拉取' ]));
			actions.appendChild(E('button', {
				'class': 'btn cbi-button',
				'click': h(function() { self.runAction(p, 'down'); })
			}, [ '清理' ]));
			actions.appendChild(E('button', {
				'class': 'btn cbi-button',
				'click': h(function() { self.runAction(p, 'config'); })
			}, [ '校验' ]));
			actions.appendChild(E('button', {
				'class': 'btn cbi-button',
				'click': h(function() { self.openLog(p); })
			}, [ '日志' ]));

			if (p.editable) {
				actions.appendChild(E('button', {
					'class': 'btn cbi-button',
					'click': h(function() { self.openEditor(p); })
				}, [ '编辑' ]));
				actions.appendChild(E('button', {
					'class': 'btn cbi-button cbi-button-negative',
					'click': h(function() { self.confirmRemove(p); })
				}, [ '删除' ]));
			}
		}

		return E('div', { 'class': 'dc-card dc-card-' + state }, [
			head, pathLine, svc, meta, actions
		]);
	},

	/* ---------------------------------------------------------------- 数据刷新 */

	sigOf: function() {
		try { return JSON.stringify([ this.projects, this.roots ]); }
		catch (e) { return null; }
	},

	refresh: function(verbose) {
		var self = this;
		return callList().then(function(r) {
			if (!r || r.ok === false) {
				if (verbose) toast('刷新失败：' + errText(r), 'warning');
				return;
			}
			var oldSig = self._sig;
			self.projects = r.projects || [];
			self.roots = (r.roots && r.roots.length) ? r.roots : self.roots;
			self._sig = self.sigOf();
			// 轮询刷新时数据未变就不重绘，避免每 8 秒整表闪烁、打断点击。
			if (self._sig === null || self._sig !== oldSig || verbose)
				self.renderGrid();
			if (verbose) toast('已刷新（%d 个项目）'.format(self.projects.length));
		}).catch(function(e) {
			if (verbose) toast('刷新失败：' + e, 'warning');
		});
	},

	/* ---------------------------------------------------------------- 动作执行 */

	runAction: function(p, action) {
		var self = this;
		var label = {
			up: '启动', stop: '停止', restart: '重启', build: '构建',
			pull: '拉取镜像', down: '清理', config: '校验'
		}[action] || action;

		if (action == 'down' && !confirm('「清理」会执行 docker compose down，停止并移除该项目的容器（数据卷保留）。确定继续？'))
			return Promise.resolve();

		return callAction(p.dir, action).then(function(r) {
			if (!r || r.ok === false) {
				toast(label + '失败：' + errText(r), 'danger');
				if (r && r.busy) self.refresh(false);
				return;
			}
			self.openLog(p, action);
		}).catch(function(e) {
			toast(label + '失败：' + e, 'danger');
		});
	},

	confirmRemove: function(p) {
		var self = this;
		var withDir = E('input', { 'type': 'checkbox', 'id': 'dc-rmdir', 'checked': 'checked' });

		var body = E('div', { 'class': 'dc-modal-body' }, [
			E('p', {}, '将要删除项目「%s」。'.format(p.name)),
			E('label', { 'class': 'dc-check' }, [ withDir, ' 同时删除项目目录：' + p.dir ]),
			E('p', { 'class': 'dc-muted' }, '若不勾选，只删除 compose 文件，保留目录里的其他内容（如挂载的数据）。')
		]);

		var footer = E('div', { 'class': 'right' }, [
			E('button', { 'class': 'btn cbi-button', 'click': function() { ui.hideModal(); } }, [ '取消' ]),
			E('button', {
				'class': 'btn cbi-button cbi-button-negative',
				'click': function() {
					var rmdir = document.getElementById('dc-rmdir').checked;
					ui.hideModal();
					callRemove(p.dir, rmdir ? true : false).then(function(r) {
						if (!r || r.ok === false) {
							toast('删除失败：' + errText(r), 'danger');
							return;
						}
						toast('已删除 ' + p.name);
						self.refresh(false);
					}).catch(function(e) { toast('删除失败：' + e, 'danger'); });
				}
			}, [ '删除' ])
		]);

		ui.showModal('删除项目', [ body, footer ]);
	},

	/* ---------------------------------------------------------------- 日志窗口 */

	openLog: function(p, action) {
		var self = this;
		var pre = E('pre', { 'class': 'dc-log' }, '正在启动任务…');
		var stateLine = E('div', { 'class': 'dc-log-state' }, '');
		var offset = 0;
		var stopped = false;

		var stopBtn = E('button', { 'class': 'btn cbi-button', 'click': function() { stopped = true; ui.hideModal(); } }, [ '关闭' ]);
		var refreshBtn = E('button', { 'class': 'btn cbi-button', 'click': function() { self.refresh(false); } }, [ '刷新列表' ]);

		ui.showModal('任务日志 - ' + p.name + (action ? ('（' + action + '）') : ''), [
			stateLine,
			pre,
			E('div', { 'class': 'right' }, [ refreshBtn, stopBtn ])
		]);

		function poll() {
			if (stopped) return;
			callJob(p.dir, offset).then(function(r) {
				if (stopped) return;
				if (!r || r.ok === false) {
					stateLine.textContent = '读取日志失败：' + errText(r);
					return;
				}
				if (r.log) {
					pre.appendChild(document.createTextNode(r.log));
					pre.scrollTop = pre.scrollHeight;
				}
				offset = r.offset || offset;

				if (r.state == 'idle') {
					stateLine.textContent = '尚未执行过任务';
					return;
				}

				if (r.running) {
					stateLine.innerHTML = '<span class="dc-spinner"></span> 运行中：' + (r.action || '');
					window.setTimeout(poll, 900);
				}
				else {
					var ok = (r.rc === 0);
					stateLine.innerHTML = '<span class="dc-badge ' + (ok ? 'dc-badge-running' : 'dc-badge-error') + '">'
						+ (ok ? '完成' : ('失败 rc=' + r.rc)) + '</span> ' + (r.action || '')
						+ (r.ended ? (' 结束于 ' + fmtTime(r.ended)) : '');
					self.refresh(false);
				}
			}).catch(function(e) {
				if (stopped) return;
				stateLine.textContent = '读取日志失败：' + e;
			});
		}

		poll();
	},

	/* ---------------------------------------------------------------- 编辑器 */

	openEditor: function(p) {
		var self = this;
		var editing = !!p;

		if (!this.roots.length) {
			toast('还没有保存位置，请先设置', 'warning');
			this.openRoots();
			return;
		}

		var rootSel = E('select', { 'class': 'cbi-input-select' });
		this.roots.forEach(function(r) {
			rootSel.appendChild(E('option', { 'value': r, 'selected': editing && p.dir.indexOf(r) === 0 ? 'selected' : null }, r));
		});

		var subInput = E('input', {
			'type': 'text',
			'class': 'cbi-input-text',
			'placeholder': '项目目录名，例如 immich',
			'value': editing ? p.dir.replace(/^.*\//, '') : ''
		});

		var fileSel = E('select', { 'class': 'cbi-input-select' });
		FILE_NAMES.forEach(function(f) {
			fileSel.appendChild(E('option', { 'value': f, 'selected': editing && p.file === f ? 'selected' : null }, f));
		});

		var fullPath = E('input', {
			'type': 'text',
			'class': 'cbi-input-text dc-readonly',
			'readonly': 'readonly',
			'value': editing ? p.dir : joinPath(this.roots[0], '')
		});

		var ta = E('textarea', {
			'class': 'dc-editor',
			'spellcheck': 'false',
			'placeholder': '在此粘贴 compose 脚本…'
		});
		ta.value = '';

		var errBox = E('div', { 'class': 'dc-alert dc-alert-warn', 'style': 'display:none' });

		// 用「浏览」选过目录后就以它为准；再改根目录/子目录则重置
		var customPath = null;

		function syncPath() {
			if (customPath) return;
			var root = rootSel.value;
			var sub = (subInput.value || '').trim().replace(/^\/+|\/+$/g, '');
			fullPath.value = sub ? joinPath(root, sub) : root;
		}

		rootSel.addEventListener('change', function() { customPath = null; syncPath(); });
		subInput.addEventListener('input', function() { customPath = null; syncPath(); });

		var fileInput = E('input', {
			'type': 'file',
			'accept': '.yml,.yaml,.txt',
			'style': 'display:none',
			'change': function(ev) {
				var f = ev.target.files && ev.target.files[0];
				if (!f) return;
				var reader = new FileReader();
				reader.onload = function() {
					ta.value = String(reader.result || '');
					var base = f.name.replace(/^.*[\\\/]/, '');
					if (FILE_NAMES.indexOf(base) >= 0)
						fileSel.value = base;
					toast('已载入 ' + f.name + '（' + fmtSize(f.size) + '）');
				};
				reader.readAsText(f);
			}
		});

		var body = E('div', { 'class': 'dc-modal-body dc-editor-body' }, [
			errBox,
			E('div', { 'class': 'dc-field' }, [
				E('label', {}, '保存位置'),
				E('div', { 'class': 'dc-field-row' }, [ rootSel, subInput ]),
				E('div', { 'class': 'dc-field-row' }, [
					fullPath,
					E('button', {
						'class': 'btn cbi-button',
						'click': function() {
							self.openBrowse(fullPath.value || self.roots[0], function(picked) {
								customPath = picked;
								fullPath.value = picked;
							});
						}
					}, [ '浏览…' ])
				])
			]),
			E('div', { 'class': 'dc-field' }, [
				E('label', {}, '文件名'),
				E('div', { 'class': 'dc-field-row' }, [
					fileSel,
					E('button', { 'class': 'btn cbi-button', 'click': function() { fileInput.click(); } }, [ '从本地文件导入' ]),
					fileInput,
					E('button', { 'class': 'btn cbi-button', 'click': function() { ta.value = SAMPLE; } }, [ '插入示例' ])
				])
			]),
			E('div', { 'class': 'dc-field' }, [
				E('label', {}, '编排脚本'),
				ta
			])
		]);

		var saveBtn = E('button', {
			'class': 'btn cbi-button cbi-button-positive important',
			'click': function() {
				var dir = fullPath.value;
				var file = fileSel.value;
				var content = ta.value;

				if (!content || !content.trim()) {
					errBox.style.display = '';
					dom.content(errBox, '脚本内容不能为空');
					return;
				}

				saveBtn.disabled = true;
				callSave(dir, file, content).then(function(r) {
					saveBtn.disabled = false;
					if (!r || r.ok === false) {
						errBox.style.display = '';
						dom.content(errBox, '保存失败：' + errText(r));
						return;
					}
					ui.hideModal();
					toast('已保存到 ' + r.dir + '/' + r.file);
					self.refresh(false);
				}).catch(function(e) {
					saveBtn.disabled = false;
					errBox.style.display = '';
					dom.content(errBox, '保存失败：' + e);
				});
			}
		}, [ editing ? '保存修改' : '创建项目' ]);

		var footer = E('div', { 'class': 'right' }, [
			E('button', { 'class': 'btn cbi-button', 'click': function() { ui.hideModal(); } }, [ '取消' ]),
			saveBtn
		]);

		ui.showModal(editing ? ('编辑 - ' + p.name) : '新建编排项目', [ body, footer ]);

		if (editing) {
			callRead(p.dir, p.file).then(function(r) {
				if (r && r.ok !== false) ta.value = r.content || '';
			});
		}
	},

	/* ---------------------------------------------------------------- 上传入口 */

	openUpload: function() {
		var self = this;
		var ta = E('textarea', { 'class': 'dc-editor', 'placeholder': '选择文件后会显示内容，可再修改' });
		var nameInput = E('input', { 'type': 'text', 'class': 'cbi-input-text', 'value': 'docker-compose.yml' });
		var pathInput = E('input', {
			'type': 'text',
			'class': 'cbi-input-text',
			'placeholder': '目标目录，例如 /mnt/mmcblk0p7/docker-compose/myapp'
		});
		var pickBtn = E('button', {
			'class': 'btn cbi-button',
			'click': function() {
				self.openBrowse(pathInput.value || self.roots[0], function(picked) {
					pathInput.value = picked;
				});
			}
		}, [ '浏览…' ]);

		var fileInput = E('input', {
			'type': 'file',
			'accept': '.yml,.yaml,.txt',
			'change': function(ev) {
				var f = ev.target.files && ev.target.files[0];
				if (!f) return;
				var reader = new FileReader();
				reader.onload = function() {
					ta.value = String(reader.result || '');
					var base = f.name.replace(/^.*[\\\/]/, '');
					nameInput.value = base;
					if (!pathInput.value)
						pathInput.value = joinPath(self.roots[0], base.replace(/\.ya?ml$/, ''));
				};
				reader.readAsText(f);
			}
		});

		var body = E('div', { 'class': 'dc-modal-body' }, [
			E('div', { 'class': 'dc-field' }, [
				E('label', {}, '选择本地文件'),
				fileInput
			]),
			E('div', { 'class': 'dc-field' }, [
				E('label', {}, '目标目录'),
				E('div', { 'class': 'dc-field-row' }, [ pathInput, pickBtn ])
			]),
			E('div', { 'class': 'dc-field' }, [
				E('label', {}, '文件名'),
				nameInput
			]),
			E('div', { 'class': 'dc-field' }, [
				E('label', {}, '内容预览（可直接改）'),
				ta
			])
		]);

		var footer = E('div', { 'class': 'right' }, [
			E('button', { 'class': 'btn cbi-button', 'click': function() { ui.hideModal(); } }, [ '取消' ]),
			E('button', {
				'class': 'btn cbi-button cbi-button-positive important',
				'click': function() {
					var dir = (pathInput.value || '').trim();
					var file = (nameInput.value || '').trim();
					if (!dir || !file || !ta.value.trim()) {
						toast('目录、文件名和内容都不能为空', 'warning');
						return;
					}
					callSave(dir, file, ta.value).then(function(r) {
						if (!r || r.ok === false) {
							toast('上传失败：' + errText(r), 'danger');
							return;
						}
						ui.hideModal();
						toast('已上传到 ' + r.dir + '/' + r.file);
						self.refresh(false);
					}).catch(function(e) { toast('上传失败：' + e, 'danger'); });
				}
			}, [ '上传' ])
		]);

		ui.showModal('上传 compose 脚本', [ body, footer ]);
	},

	/* ---------------------------------------------------------------- 目录选择器 */

	openBrowse: function(startPath, onPick) {
		var self = this;
		var cur = startPath || '/';
		var listBox = E('div', { 'class': 'dc-browse-list' });
		var pathLabel = E('div', { 'class': 'dc-browse-path' }, cur);

		function load(path) {
			callBrowse(path).then(function(r) {
				if (!r || r.ok === false) {
					toast('无法打开目录：' + errText(r), 'warning');
					return;
				}
				cur = r.path;
				pathLabel.textContent = cur;
				dom.content(listBox, (r.dirs || []).map(function(d) {
					return E('div', { 'class': 'dc-browse-row' }, [
						E('a', {
							'href': '#',
							'click': function(ev) {
								ev.preventDefault();
								load(d.path);
							}
						}, [ '📁 ' + d.name ]),
						d.has_compose ? E('span', { 'class': 'dc-tag dc-tag-ok' }, 'compose') : null
					]);
				}).concat([
					E('div', { 'class': 'dc-browse-row' }, [
						E('a', {
							'href': '#',
							'click': function(ev) { ev.preventDefault(); load(r.parent || '/'); }
						}, [ '⬆ 上一层' ])
					])
				]));
			});
		}

		var footer = E('div', { 'class': 'right' }, [
			E('button', { 'class': 'btn cbi-button', 'click': function() { ui.hideModal(); } }, [ '取消' ]),
			E('button', {
				'class': 'btn cbi-button cbi-button-positive',
				'click': function() {
					var picked = cur;
					ui.hideModal();
					onPick(picked);
				}
			}, [ '选择此目录' ])
		]);

		ui.showModal('选择目录', [ pathLabel, listBox, footer ]);
		load(cur);
	},

	/* ---------------------------------------------------------------- 保存位置设置 */

	openRoots: function() {
		var self = this;
		var listBox = E('div', { 'class': 'dc-roots' });

		function renderRoots(roots) {
			dom.content(listBox, roots.map(function(r) {
				return E('div', { 'class': 'dc-root-row' }, [
					E('code', {}, r),
					E('button', {
						'class': 'btn cbi-button cbi-button-negative',
						'click': function() {
							callRootRemove(r).then(function(res) {
								if (!res || res.ok === false) {
									toast('删除失败：' + errText(res), 'danger');
									return;
								}
								self.roots = res.roots;
								renderRoots(res.roots);
								self.refresh(false);
							});
						}
					}, [ '移除' ])
				]);
			}).concat([ E('div', { 'class': 'dc-muted' }, '项目只会出现在这些目录下（含一级子目录）。' ) ]));
		}

		var addInput = E('input', { 'type': 'text', 'class': 'cbi-input-text', 'placeholder': '/mnt/xxx/docker-compose' });
		var addBtn = E('button', {
			'class': 'btn cbi-button',
			'click': function() {
				self.openBrowse(addInput.value || '/', function(picked) { addInput.value = picked; });
			}
		}, [ '浏览…' ]);
		var okBtn = E('button', {
			'class': 'btn cbi-button cbi-button-positive',
			'click': function() {
				var p = (addInput.value || '').trim();
				if (!p) return;
				callRootAdd(p).then(function(res) {
					if (!res || res.ok === false) {
						toast('添加失败：' + errText(res), 'danger');
						return;
					}
					self.roots = res.roots;
					renderRoots(res.roots);
					addInput.value = '';
					self.refresh(false);
				});
			}
		}, [ '添加' ]);

		ui.showModal('保存位置', [
			E('div', { 'class': 'dc-modal-body' }, [
				E('p', {}, '新建/上传项目时只能落到下面这些目录里，避免误写系统文件。'),
				listBox,
				E('div', { 'class': 'dc-field-row' }, [ addInput, addBtn, okBtn ])
			]),
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'btn cbi-button', 'click': function() { ui.hideModal(); } }, [ '关闭' ])
			])
		]);

		renderRoots(this.roots);
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
