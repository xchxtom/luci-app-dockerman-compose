#!/usr/bin/env ucode

// Copyright 2026
// Licensed to the public under the Apache License 2.0.
//
// dockerman-compose 后端（LuCI JS / ucode 版 rpcd 插件）
//
// 暴露 ubus 对象 dockerman.compose，供 view/dockerman/compose.js 调用。
// 只做三件事：
//   1. 项目发现与状态聚合（读文件系统 + docker compose ls + docker ps）
//   2. compose 文件的读 / 写 / 删（限制在「保存位置」白名单内）
//   3. 把耗时的 compose 动作丢给 compose-job.sh 后台执行，前端轮询日志
//
// 与 Lua 版（luci-app-dockerman 的 compose.lua）功能对齐，但完全重写以适配
// 本包的 rpcd-ucode 架构，不依赖 luci-compat / nixio。

'use strict';

import * as fs from 'fs';
import { cursor } from 'uci';

const CFG_FILE   = '/etc/dockerman-compose.json';
const RUNDIR     = '/var/run/dockerman-compose';
const JOB_SCRIPT = '/usr/libexec/dockerman/compose-job.sh';

const COMPOSE_FILES = [ 'compose.yaml', 'compose.yml', 'docker-compose.yaml', 'docker-compose.yml' ];
const FALLBACK_ROOTS = [ '/root/docker-compose' ];

const ACTIONS = [ 'up', 'build', 'pull', 'start', 'stop', 'restart', 'down', 'config', 'logs', 'ps' ];
const MAX_CONTENT = 512 * 1024;
const MAX_LOG_READ = 256 * 1024;

/* ------------------------------------------------------------------ 基础工具 */

function shq(s) {
	return `'${replace(`${s}`, `'`, `'\\''`)}'`;
}

// 执行命令并拿到 stdout（stderr 合并进来），返回 { code, out }
function run(argv) {
	let line = join(' ', map(argv, shq)) + ' 2>&1';
	let p = fs.popen(line);
	if (!p)
		return { code: -1, out: '' };
	let out = p.read('all') ?? '';
	let rc = null;
	try { rc = p.close(); } catch { rc = null; }
	return { code: (type(rc) == 'int') ? rc : 0, out };
}

function cmd_exists(cmd) {
	let r = run([ 'sh', '-c', `command -v ${shq(cmd)}` ]);
	return (r.code == 0 && length(trim(r.out)) > 0);
}

// compose 探测结果缓存（同一进程内只探测一次）：
// compose_mode() 过去每次调用都要起一遍 `docker compose version`，
// 一次 status/list 会重复探测 3~6 次（每次 ~120ms），是页面加载慢的主因。
let _probe = null;

function compose_probe() {
	if (_probe) return _probe;
	let p = { mode: null, version: null };
	let r = run([ 'docker', 'compose', 'version', '--short' ]);
	if (r.code == 0) {
		p.mode = 'docker compose';
		p.version = length(trim(r.out)) ? trim(r.out) : null;
	}
	else {
		r = run([ 'docker-compose', 'version', '--short' ]);
		if (r.code == 0) {
			p.mode = 'docker-compose';
			p.version = length(trim(r.out)) ? trim(r.out) : null;
		}
		else if (cmd_exists('docker-compose'))
			p.mode = 'docker-compose';
	}
	_probe = p;
	return p;
}

function compose_mode() {
	return compose_probe().mode;
}

// 把 compose 子命令拼成 argv 后执行（ucode 的数组不支持 + 拼接，必须逐个 push）
function compose_run(args) {
	let m = compose_mode();
	if (!m) return { code: -1, out: '' };
	let argv = [];
	if (m == 'docker compose') {
		push(argv, 'docker');
		push(argv, 'compose');
	}
	else {
		push(argv, 'docker-compose');
	}
	for (let a in args) push(argv, a);
	return run(argv);
}

function compose_version() {
	return compose_probe().version;
}

function hash32(str) {
	let h = 5381;
	for (let i = 0; i < length(str); i++)
		h = (h * 33 + ord(str, i)) % 4294967296;
	return h;
}

function hex8(n) {
	return substr(sprintf('%08x', n), 0, 8);
}

function dirname(p) {
	let i = rindex(p, '/');
	if (i == null || i < 0) return '.';
	if (i == 0) return '/';
	return substr(p, 0, i);
}

function rindex(s, ch) {
	for (let i = length(s) - 1; i >= 0; i--)
		if (ord(s, i) == ord(ch, 0)) return i;
	return -1;
}

function basename(p) {
	let t = trim(`${p}`, '/');
	let i = rindex(t, '/');
	return (i < 0) ? t : substr(t, i + 1);
}

function is_dir(p) {
	let st = fs.stat(p);
	return st && st.type == 'directory';
}

function exists(p) {
	return fs.access(p) === true;
}

function sanitize(name) {
	return substr(replace(`${name}`, /[^A-Za-z0-9_-]+/g, '_'), 0, 24) || 'project';
}

/* ------------------------------------------------------------------ 配置 */

// 默认保存位置：跟着 dockerd 的数据盘走（通常是外置存储），再兜一个 /root
function default_roots() {
	let out = [];
	try {
		let ctx = cursor();
		let dr = ctx.get('dockerd', 'globals', 'data_root');
		ctx.unload();
		if (dr && length(dr))
			push(out, `${trim(dr, '/') ? '/' + trim(dr, '/') : '/'}/docker-compose`);
	} catch { }
	for (let r in FALLBACK_ROOTS) push(out, r);
	return out;
}

function cfg() {
	let c = null;
	let raw = fs.readfile(CFG_FILE);
	if (raw) {
		try { c = json(raw); } catch { c = null; }
	}
	if (type(c) != 'object' || c == null) c = {};
	if (type(c.roots) != 'array' || !length(c.roots)) c.roots = default_roots();
	if (type(c.compose) != 'string') c.compose = 'auto';
	return c;
}

function cfg_save(c) {
	return fs.writefile(CFG_FILE, sprintf('%.J\n', c)) != null;
}

function roots() {
	let c = cfg();
	let out = [];
	for (let r in c.roots) {
		let p = trim(`${r}`);
		if (!length(p)) continue;
		p = trim(p, '/') ? `/${trim(p, '/')}` : '/';
		push(out, p);
	}
	return length(out) ? out : default_roots();
}

// 归一化 + 安全校验：绝对路径、无 ..、无控制字符
function norm_path(p) {
	if (type(p) != 'string') return null;
	p = trim(p);
	if (!length(p) || substr(p, 0, 1) != '/') return null;
	if (match(p, /\.\./)) return null;
	for (let i = 0; i < length(p); i++)
		if (ord(p, i) < 32) return null;
	let rp = fs.realpath(p);
	if (rp) p = rp;
	// 去掉尾部斜杠（根目录除外）
	while (length(p) > 1 && substr(p, length(p) - 1) == '/')
		p = substr(p, 0, length(p) - 1);
	return p;
}

function under_roots(dir) {
	let d = norm_path(dir);
	if (!d) return false;
	for (let r in roots()) {
		let rr = fs.realpath(r) ?? r;
		rr = trim(rr, '/') ? `/${trim(rr, '/')}` : '/';
		if (d == rr || substr(d, 0, length(rr) + 1) == rr + '/')
			return true;
	}
	return false;
}

/* ------------------------------------------------------------------ 项目发现 */

function compose_file_of(dir) {
	for (let f in COMPOSE_FILES)
		if (exists(`${dir}/${f}`)) return f;
	return null;
}

function list_compose_files(dir) {
	let out = [];
	let names = fs.lsdir(dir) ?? [];
	sort(names);
	for (let n in names)
		if (match(n, /^[A-Za-z0-9._-]+\.ya?ml$/))
			push(out, n);
	return out;
}

function scan_projects() {
	let out = [];
	for (let root in roots()) {
		let rp = fs.realpath(root) ?? root;
		if (!is_dir(rp)) continue;
		let f0 = compose_file_of(rp);
		if (f0) push(out, { dir: rp, file: f0, managed: true });
		let names = fs.lsdir(rp) ?? [];
		sort(names);
		for (let n in names) {
			if (substr(n, 0, 1) == '.') continue;
			let d = `${rp}/${n}`;
			if (!is_dir(d)) continue;
			let f = compose_file_of(d);
			if (f) push(out, { dir: d, file: f, managed: true });
		}
	}
	return out;
}

function compose_ls() {
	if (!compose_mode()) return [];
	let r = compose_run([ 'ls', '-a', '--format', 'json' ]);
	if (r.code != 0) return [];
	let v = null;
	try { v = json(trim(r.out)); } catch { v = null; }
	return (type(v) == 'array') ? v : [];
}

function docker_containers() {
	let r = run([ 'docker', 'ps', '-a',
		'--filter', 'label=com.docker.compose.project',
		'--format', '{{json .}}' ]);
	if (r.code != 0) return [];
	let out = [];
	for (let line in split(trim(r.out), /\n/)) {
		line = trim(line);
		if (!length(line)) continue;
		let c = null;
		try { c = json(line); } catch { c = null; }
		if (type(c) == 'object' && c) push(out, c);
	}
	return out;
}

function label_of(container, key) {
	let labels = container.Labels ?? '';
	for (let pair in split(labels, ',')) {
		let i = rindex(pair, '=');
		if (i < 0) continue;
		if (substr(pair, 0, i) == key)
			return substr(pair, i + 1);
	}
	return null;
}

function job_key(dir) {
	return `${sanitize(basename(dir))}-${hex8(hash32(dir))}`;
}

function index_of(s, ch) {
	for (let i = 0; i < length(s); i++)
		if (ord(s, i) == ord(ch, 0)) return i;
	return -1;
}

function read_status(dir) {
	let p = `${RUNDIR}/${job_key(dir)}.status`;
	let raw = fs.readfile(p);
	if (raw == null) {
		try { raw = fs.readfile(p); } catch { raw = null; }
	}
	if (!raw) return null;
	let st = {};
	for (let line in split(trim(raw), /\n/)) {
		let i = index_of(line, '=');
		if (i < 0) continue;
		st[substr(line, 0, i)] = substr(line, i + 1);
	}
	return st;
}

function job_running(dir) {
	let st = read_status(dir);
	if (!st) return false;
	if (st.state != 'running') return false;
	let pid = int(st.pid ?? 0);
	if (pid > 0 && !exists(`/proc/${pid}`)) return false;
	return true;
}

function job_state(dir) {
	let st = read_status(dir);
	if (!st) return null;
	return {
		state: st.state ?? '',
		action: st.action ?? '',
		rc: (st.rc != null && st.rc != '') ? int(st.rc) : null,
		started: int(st.started ?? 0),
		ended: (st.ended && length(st.ended)) ? int(st.ended) : null,
		running: job_running(dir)
	};
}

/* ------------------------------------------------------------------ API */

function api_status() {
	let p = compose_probe();
	return {
		ok: true,
		compose: p.mode,
		compose_version: p.version,
		docker: p.mode ? true : cmd_exists('docker'),
		roots: roots(),
		rundir: RUNDIR
	};
}

function compose_of_root(root) {
	let out = [];
	if (compose_file_of(root)) push(out, root);
	for (let n in fs.lsdir(root) ?? [])
		if (substr(n, 0, 1) != '.' && is_dir(`${root}/${n}`) && compose_file_of(`${root}/${n}`))
			push(out, `${root}/${n}`);
	return out;
}

function api_dirs() {
	let out = [];
	for (let r in roots()) {
		let st = fs.stat(r);
		push(out, {
			path: r,
			exists: (st && st.type == 'directory') ? true : false,
			projects: (st && st.type == 'directory') ? length(compose_of_root(r)) : 0
		});
	}
	return { roots: out };
}

function api_root_add(path) {
	let p = norm_path(path);
	if (!p) return { ok: false, error: '路径不合法' };
	if (!is_dir(p)) return { ok: false, error: '目录不存在' };
	let c = cfg();
	for (let r in c.roots)
		if (trim(r, '/') == trim(p, '/')) return { ok: true, roots: roots() };
	push(c.roots, p);
	if (!cfg_save(c)) return { ok: false, error: '写入配置失败' };
	return { ok: true, roots: roots() };
}

function api_root_remove(path) {
	let p = norm_path(path);
	if (!p) return { ok: false, error: '路径不合法' };
	let c = cfg();
	let keep = [];
	for (let r in c.roots)
		if (trim(r, '/') != trim(p, '/')) push(keep, r);
	if (!length(keep)) return { ok: false, error: '至少要保留一个保存位置' };
	c.roots = keep;
	if (!cfg_save(c)) return { ok: false, error: '写入配置失败' };
	return { ok: true, roots: roots() };
}

function api_browse(path) {
	let p = norm_path(path ?? '/') ?? '/';
	let st = fs.stat(p);
	if (!st || st.type != 'directory')
		return { ok: false, error: '目录不存在', path: p, dirs: [] };
	let dirs = [];
	let names = fs.lsdir(p) ?? [];
	sort(names);
	for (let n in names) {
		if (substr(n, 0, 1) == '.') continue;
		let d = (p == '/') ? `/${n}` : `${p}/${n}`;
		if (!is_dir(d)) continue;
		push(dirs, {
			name: n,
			path: d,
			has_compose: compose_file_of(d) != null
		});
		if (length(dirs) >= 400) break;
	}
	return {
		ok: true,
		path: p,
		parent: (p == '/') ? null : (dirname(p) || '/'),
		roots: roots(),
		dirs: dirs
	};
}

function api_read(dir, file) {
	let d = norm_path(dir);
	if (!d) return { ok: false, error: '目录不合法' };
	if (!under_roots(d)) return { ok: false, error: '目录不在可管理的保存位置内' };
	if (!match(file ?? '', /^[A-Za-z0-9._-]+\.ya?ml$/))
		return { ok: false, error: '文件名不合法' };
	let p = `${d}/${file}`;
	let st = fs.stat(p);
	if (!st || st.type != 'file') return { ok: false, error: '文件不存在' };
	let content = fs.readfile(p);
	if (content == null) return { ok: false, error: '读取失败' };
	return {
		ok: true,
		dir: d,
		file: file,
		content: content,
		size: st.size,
		mtime: st.mtime,
		files: list_compose_files(d)
	};
}

function mkdir_p(p) {
	let acc = '';
	for (let part in split(p, '/')) {
		if (!length(part)) continue;
		acc += `/${part}`;
		let st = fs.stat(acc);
		if (!st) {
			if (!fs.mkdir(acc)) return false;
		}
		else if (st.type != 'directory')
			return false;
	}
	return true;
}

function api_save(dir, file, content) {
	let d = norm_path(dir);
	if (!d) return { ok: false, error: '目录不合法' };
	if (type(content) != 'string') return { ok: false, error: '内容不合法' };
	if (length(content) > MAX_CONTENT) return { ok: false, error: '内容过大（上限 512 KB）' };
	if (!match(file ?? '', /^[A-Za-z0-9._-]+\.ya?ml$/))
		return { ok: false, error: '文件名不合法' };
	if (!under_roots(d)) return { ok: false, error: '目录不在可管理的保存位置内' };
	if (!is_dir(d) && !mkdir_p(d)) return { ok: false, error: `无法创建目录 ${d}` };

	// 统一 LF，避免 Windows 编辑引入 CRLF 把 compose 解析搞坏
	content = replace(content, /\r\n/g, '\n');
	if (!match(content, /\n$/)) content += '\n';

	let p = `${d}/${file}`;
	if (exists(p)) {
		let bak = `${p}.bak`;
		let old = fs.readfile(p);
		if (old != null) fs.writefile(bak, old);
	}
	let n = fs.writefile(p, content);
	if (n == null) return { ok: false, error: '写入失败' };
	try { fs.chmod(p, 0644); } catch { }

	return {
		ok: true,
		dir: d,
		file: file,
		bytes: length(content),
		files: list_compose_files(d)
	};
}

function api_action(dir, action) {
	let d = norm_path(dir);
	if (!d) return { ok: false, error: '目录不合法' };
	if (!under_roots(d)) return { ok: false, error: '目录不在可管理的保存位置内' };
	if (!is_dir(d)) return { ok: false, error: '项目目录不存在' };
	if (!compose_file_of(d)) return { ok: false, error: '该目录下没有 compose 文件' };
	let hit = false;
	for (let a in ACTIONS)
		if (a == action) hit = true;
	if (!hit) return { ok: false, error: `不支持的动作：${action}` };
	if (!compose_mode()) return { ok: false, error: 'docker compose 未安装' };
	if (job_running(d))
		return { ok: false, error: '该项目已有任务在运行，请稍候', busy: true };

	let key = job_key(d);
	// 运行期目录在 tmpfs 上，重启后不存在；job 脚本自己也会 mkdir -p，这里先建好，初始状态才不会写丢
	mkdir_p(RUNDIR);
	// 云编仓库在 Windows 下提交时 compose-job.sh 丢了可执行位（装到设备是 0644），
	// 每次启动前兜底修正；缺脚本直接报错，避免后台静默失败卡在 running
	let jst = fs.stat(JOB_SCRIPT);
	if (!jst || jst.type != 'file')
		return { ok: false, error: `后台任务脚本缺失：${JOB_SCRIPT}` };
	try { fs.chmod(JOB_SCRIPT, 0755); } catch { }

	// 先写好初始状态，消除前端第一次轮询时的竞态
	let st = `state=running\naction=${action}\ndir=${d}\nrc=\npid=0\nstarted=${time()}\nended=\n`;
	fs.writefile(`${RUNDIR}/${key}.status`, st);

	// 不能再用 -x /bin/sh：BusyBox start-stop-daemon 的 -S 会先扫描 /proc 匹配同命令进程，
	// -x /bin/sh 会命中系统里常驻的 shell 脚本（如 homeproxy 的 clean_log.sh），
	// 直接判定 "/bin/sh is already running" 返回 rc=1 → 所有动作都报「启动后台任务失败」。
	// 改用脚本自身路径作为匹配目标与执行程序（shebang 为 /bin/sh），不会与任何 /bin/sh 进程冲突。
	let rc = system([ 'start-stop-daemon', '-S', '-b', '-x', JOB_SCRIPT, '--',
		key, d, action ]);

	// start-stop-daemon 成功返回 0；作业脚本自己会覆盖状态文件
	if (rc != 0) {
		// 别留下 pid=0 的 running 状态，否则之后每次都会被判成「已有任务在运行」
		fs.unlink(`${RUNDIR}/${key}.status`);
		return { ok: false, error: `启动后台任务失败（rc=${rc}）` };
	}

	return { ok: true, key: key, dir: d, action: action };
}

function api_job(dir, offset) {
	let d = norm_path(dir);
	if (!d) return { ok: false, error: '目录不合法' };
	let key = job_key(d);
	let logpath = `${RUNDIR}/${key}.log`;
	let size = 0;
	let st = fs.stat(logpath);
	if (st && st.type == 'file') size = st.size;

	offset = int(offset ?? 0);
	if (offset < 0 || offset > size) offset = 0;
	if (size - offset > MAX_LOG_READ) offset = size - MAX_LOG_READ;

	let chunk = '';
	if (size > offset) {
		let f = fs.open(logpath, 'r');
		if (f) {
			try {
				// 注意：ucode 的 file.seek() 只接受一个参数（默认 'set'），
				// 传第二个参数会静默失败并留在 0 位置。
				f.seek(offset);
				chunk = f.read(MAX_LOG_READ) ?? '';
			} catch { chunk = ''; }
			f.close();
		}
	}

	let status = job_state(d);
	return {
		ok: true,
		key: key,
		log: chunk,
		offset: size,
		size: size,
		running: status ? status.running : false,
		state: status ? status.state : 'idle',
		rc: status ? status.rc : null,
		action: status ? status.action : '',
		started: status ? status.started : 0,
		ended: status ? status.ended : null
	};
}

function rm_rf(p) {
	let st = fs.lstat ? fs.lstat(p) : fs.stat(p);
	if (!st) return true;
	if (st.type == 'directory') {
		for (let n in fs.lsdir(p) ?? [])
			rm_rf(`${p}/${n}`);
		return fs.rmdir(p);
	}
	return fs.unlink(p);
}

// 列出项目下所有容器 ID（含已停止），用于删除前保护
function compose_ps_ids(dir) {
	if (!compose_mode()) return [];
	let r = run([ 'sh', '-c', `cd ${shq(dir)} && (docker compose ps -aq 2>/dev/null || docker-compose ps -aq 2>/dev/null)` ]);
	if (r.code != 0) return [];
	let out = [];
	for (let line in split(trim(r.out), /\n/))
		if (length(trim(line))) push(out, trim(line));
	return out;
}

function api_remove(dir, rmdir) {
	let d = norm_path(dir);
	if (!d) return { ok: false, error: '目录不合法' };
	if (!under_roots(d)) return { ok: false, error: '目录不在可管理的保存位置内' };
	if (!is_dir(d)) return { ok: false, error: '目录不存在' };
	for (let r in roots())
		if (trim(fs.realpath(r) ?? r, '/') == trim(d, '/'))
			return { ok: false, error: '不能删除保存位置根目录本身' };
	if (job_running(d))
		return { ok: false, error: '该项目有任务在运行，请等待结束后再删除', busy: true };

	// 项目里还有容器（含已停止）时不允许删除，避免留下孤儿容器
	let ids = compose_ps_ids(d);
	if (length(ids))
		return { ok: false, error: `项目仍有 ${length(ids)} 个容器（含已停止），请先「清理」再删除` };

	let removed = [];
	if (rmdir) {
		if (!rm_rf(d)) return { ok: false, error: '删除目录失败' };
		push(removed, d);
	}
	else {
		for (let f in list_compose_files(d)) {
			fs.unlink(`${d}/${f}`);
			fs.unlink(`${d}/${f}.bak`);
			push(removed, `${d}/${f}`);
		}
	}

	// 清掉作业痕迹
	let key = job_key(d);
	fs.unlink(`${RUNDIR}/${key}.log`);
	fs.unlink(`${RUNDIR}/${key}.status`);

	return { ok: true, removed: removed };
}

function first_config_file(entry) {
	let parts = split(`${entry.ConfigFiles ?? ''}`, ',');
	return trim(parts[0] ?? '');
}

function api_list() {
	let found = scan_projects();
	let ls = compose_ls();
	let containers = docker_containers();

	// 容器按 compose 项目名归组
	let by_project = {};
	for (let c in containers) {
		let pn = label_of(c, 'com.docker.compose.project');
		if (!pn) continue;
		if (!by_project[pn]) by_project[pn] = [];
		push(by_project[pn], {
			service: label_of(c, 'com.docker.compose.service') ?? '',
			name: c.Names ?? '',
			state: c.State ?? '',
			status: c.Status ?? '',
			image: c.Image ?? '',
			ports: c.Ports ?? ''
		});
	}

	// compose ls 索引：按配置文件目录 & 项目名
	let ls_by_dir = {}, ls_by_name = {};
	for (let e in ls) {
		if (type(e) != 'object') continue;
		let cf = first_config_file(e);
		if (length(cf)) ls_by_dir[fs.realpath(cf) ?? cf] = e;
		if (e.Name) ls_by_name[e.Name] = e;
	}

	let projects = [];
	let seen = {};

	for (let p in found) {
		let rp = fs.realpath(p.dir) ?? p.dir;
		let name = basename(rp);
		let lsent = ls_by_dir[`${rp}/${p.file}`] ?? ls_by_dir[rp] ?? ls_by_name[name] ?? null;
		let cs = by_project[lsent ? lsent.Name : name] ?? by_project[name] ?? [];
		if (lsent && lsent.Name) cs = by_project[lsent.Name] ?? [];
		let running = 0;
		for (let c in cs) if (c.state == 'running') running++;

		let st = fs.stat(`${rp}/${p.file}`);
		let state = 'stopped';
		if (length(cs)) state = (running > 0) ? 'running' : 'exited';

		push(projects, {
			name: (lsent && lsent.Name) ? lsent.Name : name,
			dir: rp,
			file: p.file,
			files: list_compose_files(rp),
			editable: true,
			managed: p.managed,
			state: state,
			running: running,
			total: length(cs),
			services: cs,
			mtime: st ? st.mtime : null,
			size: st ? st.size : null,
			job: job_state(rp),
			ls_status: lsent ? (lsent.Status ?? '') : ''
		});
		seen[rp] = true;
	}

	// compose ls 里有、但不在保存位置内的项目：只读展示
	for (let e in ls) {
		if (type(e) != 'object' || !e.Name) continue;
		let cf = first_config_file(e);
		if (!length(cf)) continue;
		let d = dirname(fs.realpath(cf) ?? cf);
		if (seen[fs.realpath(d) ?? d]) continue;
		let cs = by_project[e.Name] ?? [];
		let running = 0;
		for (let c in cs) if (c.state == 'running') running++;
		push(projects, {
			name: e.Name,
			dir: d,
			file: basename(cf),
			files: [ basename(cf) ],
			editable: false,
			managed: false,
			state: length(cs) ? ((running > 0) ? 'running' : 'exited') : 'stopped',
			running: running,
			total: length(cs),
			services: cs,
			mtime: null,
			size: null,
			job: null,
			ls_status: e.Status ?? ''
		});
	}

	sort(projects, (a, b) => (a.name > b.name) ? 1 : ((a.name < b.name) ? -1 : 0));

	return {
		ok: true,
		compose: compose_mode(),
		compose_version: compose_version(),
		roots: roots(),
		projects: projects,
		updated: time()
	};
}

/* ------------------------------------------------------------------ 导出 */

const compose_methods = {
	status:      { args: {},                                  call: () => api_status() },
	list:        { args: {},                                  call: () => api_list() },
	dirs:        { args: {},                                  call: () => api_dirs() },
	'root_add':    { args: { path: '' },                        call: (req) => api_root_add(req.args.path) },
	'root_remove': { args: { path: '' },                        call: (req) => api_root_remove(req.args.path) },
	browse:      { args: { path: '/' },                       call: (req) => api_browse(req.args.path) },
	read:        { args: { dir: '', file: '' },               call: (req) => api_read(req.args.dir, req.args.file) },
	save:        { args: { dir: '', file: '', content: '' },  call: (req) => api_save(req.args.dir, req.args.file, req.args.content) },
	action:      { args: { dir: '', action: '' },             call: (req) => api_action(req.args.dir, req.args.action) },
	job:         { args: { dir: '', offset: 0 },              call: (req) => api_job(req.args.dir, req.args.offset) },
	remove:      { args: { dir: '', rmdir: false },           call: (req) => api_remove(req.args.dir, req.args.rmdir) }
};

const exported = { 'dockerman.compose': compose_methods };

// CLI 自测模式：ucode dockerman_compose.uc list
if (trim(fs.readfile('/proc/self/comm') ?? '') != 'rpcd') {
	let argv = ARGV ?? [];
	if (!length(argv)) {
		print('usage: dockerman_compose.uc <method> [json-args]\n');
		print('methods: ', keys(compose_methods), '\n');
		exit(1);
	}
	let name = argv[0];
	if (!compose_methods[name]) {
		print(`unknown method: ${name}\n`);
		exit(1);
	}
	let args = {};
	if (length(argv) > 1) {
		try { args = json(argv[1]); } catch { args = {}; }
	}
	print(sprintf('%J\n', compose_methods[name].call({ args: args })));
	exit(0);
}

return exported;
