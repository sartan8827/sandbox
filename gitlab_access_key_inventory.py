#!/usr/bin/env python3
"""
セルフホスト GitLab 内のアクセスキー(認証情報)を全て列挙するスクリプト

管理者トークンで REST API を走査し、以下を 1 つの CSV にまとめて出力します。
トークンの値そのものは出力しません(API も通常は返しません)。

  key_type                 取得元 API
  ------------------------ ---------------------------------------------------------
  personal_access_token    GET /personal_access_tokens (管理者: 全ユーザー分)
  impersonation_token      GET /users/:id/impersonation_tokens
  project_access_token     GET /projects/:id/access_tokens  (+ ボットユーザーの PAT)
  group_access_token       GET /groups/:id/access_tokens    (+ ボットユーザーの PAT)
  ssh_key                  GET /users/:id/keys
  deploy_key               GET /projects/:id/deploy_keys, GET /deploy_keys (未割当分)
  project_deploy_token     GET /projects/:id/deploy_tokens
  group_deploy_token       GET /groups/:id/deploy_tokens
  pipeline_trigger_token   GET /projects/:id/triggers
  cluster_agent_token      GET /projects/:id/cluster_agents/:agent_id/tokens
  runner_token             GET /runners/all, GET /runners/:id
  oauth_application        GET /applications

必要パッケージ: pip install requests

環境変数:
  GITLAB_URL    例: https://gitlab.example.com
  GITLAB_TOKEN  管理者ユーザーの read_api (または api) スコープのトークン
                ※ /personal_access_tokens 等で全件を見るには管理者権限が必須

出力 (--out-dir 配下):
  access_keys.csv  キー 1 件(デプロイキーは キー × プロジェクト)単位の明細
  errors.csv       取得できなかった API 呼び出し

例:
  python gitlab_access_key_inventory.py
  python gitlab_access_key_inventory.py --active-only --types personal_access_token,ssh_key
  python gitlab_access_key_inventory.py --limit 20 -v   # 試行
"""
import argparse
import csv
import logging
import os
import re
import sys
import threading
import time
from collections import Counter
from concurrent.futures import ThreadPoolExecutor, as_completed
from datetime import date, datetime, timezone

import requests

log = logging.getLogger("access-keys")

ALL_TYPES = [
    "personal_access_token", "impersonation_token", "project_access_token", "group_access_token",
    "ssh_key", "deploy_key", "project_deploy_token", "group_deploy_token",
    "pipeline_trigger_token", "cluster_agent_token", "runner_token", "oauth_application",
]

FIELDS = [
    "key_type", "key_id", "name", "status",
    "owner_type", "owner_id", "owner_path",
    "user_id", "username", "user_state", "is_bot", "is_admin",
    "scopes", "access_level", "can_push",
    "created_at", "expires_at", "last_used_at",
    "age_days", "days_to_expiry", "no_expiry",
    "fingerprint", "description", "source",
]

ERROR_FIELDS = ["scope", "target_id", "target_path", "endpoint", "status", "detail"]

ACCESS_LEVELS = {0: "none", 5: "minimal", 10: "guest", 15: "planner", 20: "reporter",
                 30: "developer", 40: "maintainer", 50: "owner"}

# プロジェクト/グループアクセストークンのボットユーザー名 (例: project_123_bot_abcd..., group_45_bot)
BOT_RE = re.compile(r"^(project|group)_(\d+)_bot")


# --------------------------------------------------------------------------- #
# GitLab API クライアント
# --------------------------------------------------------------------------- #
class ApiError(Exception):
    def __init__(self, endpoint, status, detail=""):
        super().__init__(f"{endpoint}: HTTP {status}")
        self.endpoint, self.status, self.detail = endpoint, status, detail


class GitLab:
    def __init__(self, url, token, verify=True, timeout=60):
        self.base = url.rstrip("/") + "/api/v4"
        self.s = requests.Session()
        self.s.headers["PRIVATE-TOKEN"] = token
        self.s.verify = verify
        self.timeout = timeout

    def get(self, path_or_url, params=None):
        url = path_or_url if path_or_url.startswith("http") else self.base + path_or_url
        r = None
        for attempt in range(6):
            try:
                r = self.s.get(url, params=params, timeout=self.timeout)
            except requests.RequestException as e:
                if attempt == 5:
                    raise ApiError(path_or_url, "conn_error", repr(e)[:300]) from e
                time.sleep(2 ** attempt)
                continue
            if r.status_code == 429 or r.status_code >= 500:
                try:
                    wait = int(r.headers.get("Retry-After", ""))
                except ValueError:
                    wait = 2 ** attempt
                log.debug("retry %s in %ss (status %s)", url, wait, r.status_code)
                time.sleep(wait)
                continue
            return r
        return r

    def get_json(self, path, params=None):
        r = self.get(path, params)
        if not r.ok:
            raise ApiError(path, r.status_code, r.text[:300])
        return r.json()

    def paginate(self, path, params=None):
        """Link ヘッダーの rel=next を辿る(offset / keyset 両対応)"""
        r = self.get(path, dict(params or {}, per_page=100))
        while True:
            if not r.ok:
                raise ApiError(path, r.status_code, r.text[:300])
            yield from r.json()
            nxt = r.links.get("next", {}).get("url")
            if not nxt:
                break
            r = self.get(nxt)


# --------------------------------------------------------------------------- #
# 共通処理
# --------------------------------------------------------------------------- #
TODAY = datetime.now(timezone.utc).date()


def to_date(v):
    if not v:
        return None
    try:
        return date.fromisoformat(str(v)[:10])
    except ValueError:
        return None


def status_of(revoked=False, expires_at=None, active=None, expired=None):
    if revoked:
        return "revoked"
    exp = to_date(expires_at)
    if expired or (exp and exp < TODAY):
        return "expired"
    if active is False:
        return "inactive"
    return "active"


def make_row(key_type, item, source, **kw):
    """API レスポンスの共通項目から行を作る。kw で上書き"""
    created = item.get("created_at")
    expires = item.get("expires_at")
    c, e = to_date(created), to_date(expires)
    row = dict.fromkeys(FIELDS, "")
    row.update({
        "key_type": key_type,
        "key_id": item.get("id", ""),
        "name": item.get("name") or item.get("title") or item.get("description") or "",
        "status": status_of(item.get("revoked"), expires, item.get("active"), item.get("expired")),
        "scopes": ",".join(item.get("scopes") or []),
        "created_at": created or "",
        "expires_at": expires or "",
        "last_used_at": item.get("last_used_at") or item.get("last_used") or "",
        "age_days": (TODAY - c).days if c else "",
        "days_to_expiry": (e - TODAY).days if e else "",
        "no_expiry": not expires,
        "source": source,
    })
    row.update({k: v for k, v in kw.items() if v is not None})
    return row


class Collector:
    """スレッド間で共有する結果入れ物"""

    def __init__(self):
        self.lock = threading.Lock()
        self.rows = []
        self.errors = []

    def add(self, rows):
        with self.lock:
            self.rows.extend(rows)

    def error(self, scope, target_id, target_path, e):
        if isinstance(e, ApiError):
            ep, st, dt = e.endpoint, e.status, e.detail
        else:
            ep, st, dt = "", "exception", repr(e)[:300]
        log.debug("error %s %s %s %s", scope, target_path, ep, st)
        with self.lock:
            self.errors.append({"scope": scope, "target_id": target_id, "target_path": target_path,
                                "endpoint": ep, "status": st, "detail": dt})


def try_list(col, scope, tid, tpath, path, params=None):
    """一覧系 API を全件取得。404(機能無効/未対応バージョン) は空扱い、それ以外は errors へ"""
    try:
        return list(col_gl.paginate(path, params))
    except ApiError as e:
        if e.status != 404:
            col.error(scope, tid, tpath, e)
        return []
    except Exception as e:  # noqa: BLE001
        col.error(scope, tid, tpath, e)
        return []


col_gl = None  # main() で設定


def run_parallel(items, fn, workers, label):
    if not items:
        return
    with ThreadPoolExecutor(max_workers=workers) as ex:
        futs = [ex.submit(fn, it) for it in items]
        for i, fut in enumerate(as_completed(futs), 1):
            fut.result()
            if i % 200 == 0 or i == len(items):
                log.info("%s: %d/%d 完了", label, i, len(items))


# --------------------------------------------------------------------------- #
# ユーザー単位 (PAT / なりすましトークン / SSH キー)
# --------------------------------------------------------------------------- #
def user_fields(u):
    if not u:
        return {}
    return {"user_id": u.get("id", ""), "username": u.get("username", ""),
            "user_state": u.get("state", ""), "is_bot": bool(u.get("bot")),
            "is_admin": bool(u.get("is_admin"))}


def collect_pats(col, users, types):
    """/personal_access_tokens(管理者は全ユーザー分)。ボットの PAT はプロジェクト/グループ トークンとして分類"""
    rows = {}
    for t in try_list(col, "instance", "", "", "/personal_access_tokens"):
        u = users.get(t.get("user_id"), {"id": t.get("user_id")})
        kind, owner = "personal_access_token", {"owner_type": "user", "owner_id": u.get("id", ""),
                                                "owner_path": u.get("username", "")}
        m = BOT_RE.match(u.get("username") or "") if u.get("bot") else None
        if m:
            kind = f"{m.group(1)}_access_token"
            owner = {"owner_type": m.group(1), "owner_id": m.group(2), "owner_path": ""}
        rows[t["id"]] = make_row(kind, t, "/personal_access_tokens",
                                 description=t.get("description") or "", **owner, **user_fields(u))
    return rows


def process_user(col, u, types):
    uid, uname = u["id"], u.get("username", "")
    out = []
    if "ssh_key" in types:
        for k in try_list(col, "user", uid, uname, f"/users/{uid}/keys"):
            out.append(make_row("ssh_key", k, f"/users/{uid}/keys",
                                name=k.get("title", ""),
                                fingerprint=k.get("fingerprint_sha256") or k.get("fingerprint") or "",
                                description=k.get("usage_type") or "",
                                owner_type="user", owner_id=uid, owner_path=uname, **user_fields(u)))
    if "impersonation_token" in types and not u.get("bot"):
        for t in try_list(col, "user", uid, uname, f"/users/{uid}/impersonation_tokens",
                          {"state": "all"}):
            out.append(make_row("impersonation_token", t, f"/users/{uid}/impersonation_tokens",
                                owner_type="user", owner_id=uid, owner_path=uname, **user_fields(u)))
    col.add(out)


# --------------------------------------------------------------------------- #
# グループ単位
# --------------------------------------------------------------------------- #
def process_group(col, g, types, pat_rows, users):
    gid, gpath = g["id"], g.get("full_path", "")
    owner = {"owner_type": "group", "owner_id": gid, "owner_path": gpath}
    out = []
    if "group_access_token" in types:
        for t in try_list(col, "group", gid, gpath, f"/groups/{gid}/access_tokens"):
            merge_resource_token(col, pat_rows, users, "group_access_token", t,
                                 f"/groups/{gid}/access_tokens", owner)
    if "group_deploy_token" in types:
        for t in try_list(col, "group", gid, gpath, f"/groups/{gid}/deploy_tokens"):
            out.append(make_row("group_deploy_token", t, f"/groups/{gid}/deploy_tokens",
                                username=t.get("username", ""), **owner))
    col.add(out)


def merge_resource_token(col, pat_rows, users, kind, t, source, owner):
    """プロジェクト/グループアクセストークンを PAT 一覧の行にマージ(所属・ロールを付与)"""
    u = users.get(t.get("user_id"), {"id": t.get("user_id")})
    lvl = t.get("access_level")
    row = make_row(kind, t, source, description=t.get("description") or "",
                   access_level=ACCESS_LEVELS.get(lvl, lvl if lvl is not None else ""),
                   **owner, **user_fields(u))
    with col.lock:
        prev = pat_rows.get(t["id"])
        if prev:  # PAT 側にしかない last_used_at 等を残す
            for k, v in row.items():
                if v not in ("", None) or k not in prev:
                    prev[k] = v
        else:
            pat_rows[t["id"]] = row


# --------------------------------------------------------------------------- #
# プロジェクト単位
# --------------------------------------------------------------------------- #
def process_project(col, p, types, pat_rows, users, seen_deploy_keys):
    pid, ppath = p["id"], p.get("path_with_namespace", "")
    owner = {"owner_type": "project", "owner_id": pid, "owner_path": ppath}
    out = []

    if "project_access_token" in types:
        for t in try_list(col, "project", pid, ppath, f"/projects/{pid}/access_tokens"):
            merge_resource_token(col, pat_rows, users, "project_access_token", t,
                                 f"/projects/{pid}/access_tokens", owner)

    if "deploy_key" in types:
        for k in try_list(col, "project", pid, ppath, f"/projects/{pid}/deploy_keys"):
            with col.lock:
                seen_deploy_keys.add(k.get("id"))
            out.append(make_row("deploy_key", k, f"/projects/{pid}/deploy_keys",
                                name=k.get("title", ""), can_push=bool(k.get("can_push")),
                                fingerprint=k.get("fingerprint_sha256") or k.get("fingerprint") or "",
                                **owner))

    if "project_deploy_token" in types:
        for t in try_list(col, "project", pid, ppath, f"/projects/{pid}/deploy_tokens"):
            out.append(make_row("project_deploy_token", t, f"/projects/{pid}/deploy_tokens",
                                username=t.get("username", ""), **owner))

    if "pipeline_trigger_token" in types:
        for t in try_list(col, "project", pid, ppath, f"/projects/{pid}/triggers"):
            t = {k: v for k, v in t.items() if k != "token"}  # 値(先頭 4 文字)は出さない
            o = t.get("owner") or {}
            out.append(make_row("pipeline_trigger_token", t, f"/projects/{pid}/triggers",
                                name=t.get("description") or "", **owner,
                                **user_fields(users.get(o.get("id"), o))))

    if "cluster_agent_token" in types:
        for a in try_list(col, "project", pid, ppath, f"/projects/{pid}/cluster_agents"):
            ep = f"/projects/{pid}/cluster_agents/{a['id']}/tokens"
            for t in try_list(col, "project", pid, ppath, ep):
                # 一覧では revoked も含まれる(status: active / revoked)
                row = make_row("cluster_agent_token", t, ep,
                               description=f"agent={a.get('name', '')} {t.get('description') or ''}".strip(),
                               **owner)
                if t.get("status") == "revoked":
                    row["status"] = "revoked"
                u = users.get(t.get("created_by_user_id"))
                if u:
                    row.update(user_fields(u))
                out.append(row)

    col.add(out)


# --------------------------------------------------------------------------- #
# インスタンス単位
# --------------------------------------------------------------------------- #
def collect_orphan_deploy_keys(col, seen):
    """どのプロジェクトにも割り当てられていない(または列挙対象外のプロジェクトの)デプロイキー"""
    out = []
    for k in try_list(col, "instance", "", "", "/deploy_keys"):
        if k.get("id") in seen:
            continue
        rw = [p.get("path_with_namespace", "") for p in k.get("projects_with_write_access") or []]
        ro = [p.get("path_with_namespace", "") for p in k.get("projects_with_readonly_access") or []]
        out.append(make_row("deploy_key", k, "/deploy_keys", name=k.get("title", ""),
                            owner_type="instance", owner_path=" ".join(rw + ro),
                            can_push=bool(rw) if (rw or ro) else "",
                            fingerprint=k.get("fingerprint_sha256") or k.get("fingerprint") or "",
                            description="public" if k.get("public") else ""))
    col.add(out)


def collect_runners(col, workers):
    runners = try_list(col, "instance", "", "", "/runners/all")

    def one(r):
        try:
            d = col_gl.get_json(f"/runners/{r['id']}")
        except Exception as e:  # noqa: BLE001
            col.error("runner", r["id"], r.get("description", ""), e)
            d = r
        owner_path = " ".join(
            [x.get("path_with_namespace", "") for x in d.get("projects") or []]
            + [x.get("full_path", x.get("web_url", "")) for x in d.get("groups") or []])
        row = make_row("runner_token", {**d, "expires_at": d.get("token_expires_at")},
                       f"/runners/{r['id']}",
                       name=d.get("description") or d.get("name") or "",
                       owner_type=d.get("runner_type", ""), owner_path=owner_path,
                       last_used_at=d.get("contacted_at") or "",
                       description=f"status={d.get('status', '')} paused={d.get('paused', '')}")
        if d.get("paused") or d.get("active") is False:
            row["status"] = "inactive" if row["status"] == "active" else row["status"]
        col.add([row])

    run_parallel(runners, one, workers, "runners")


def collect_oauth_apps(col):
    out = []
    for a in try_list(col, "instance", "", "", "/applications"):
        out.append(make_row("oauth_application", {"id": a.get("id")}, "/applications",
                            name=a.get("application_name", ""), owner_type="instance",
                            description=f"client_id={a.get('application_id', '')} "
                                        f"confidential={a.get('confidential', '')} "
                                        f"callback={a.get('callback_url', '')}",
                            no_expiry=""))
    col.add(out)


# --------------------------------------------------------------------------- #
# 出力
# --------------------------------------------------------------------------- #
def write_csv(path, rows, fields):
    with open(path, "w", newline="", encoding="utf-8-sig") as f:
        w = csv.DictWriter(f, fieldnames=fields, extrasaction="ignore")
        w.writeheader()
        w.writerows(rows)


def main():
    global col_gl
    ap = argparse.ArgumentParser(description="セルフホスト GitLab のアクセスキーを全て列挙する")
    ap.add_argument("--url", default=os.environ.get("GITLAB_URL"), help="GitLab URL (既定: $GITLAB_URL)")
    ap.add_argument("--types", default=",".join(ALL_TYPES),
                    help="対象の key_type をカンマ区切りで指定 (既定: 全種類)")
    ap.add_argument("--active-only", action="store_true", help="有効なもの(status=active)だけ出力")
    ap.add_argument("--workers", type=int, default=8, help="並列数 (既定: 8)")
    ap.add_argument("--limit", type=int, help="ユーザー/グループ/プロジェクトそれぞれの処理件数上限 (試行用)")
    ap.add_argument("--out-dir", default="out", help="出力ディレクトリ (既定: ./out)")
    ap.add_argument("--insecure", action="store_true", help="TLS 証明書検証を無効化")
    ap.add_argument("-v", "--verbose", action="store_true")
    args = ap.parse_args()

    logging.basicConfig(level=logging.DEBUG if args.verbose else logging.INFO,
                        format="%(asctime)s %(levelname)s %(message)s")
    token = os.environ.get("GITLAB_TOKEN")
    if not args.url or not token:
        sys.exit("GITLAB_URL (--url) と GITLAB_TOKEN を設定してください")
    types = {t.strip() for t in args.types.split(",") if t.strip()}
    unknown = types - set(ALL_TYPES)
    if unknown:
        sys.exit(f"不明な --types: {', '.join(sorted(unknown))}  (指定可能: {', '.join(ALL_TYPES)})")
    if args.insecure:
        requests.packages.urllib3.disable_warnings()

    gl = col_gl = GitLab(args.url, token, verify=not args.insecure)
    try:
        me = gl.get_json("/user")
    except ApiError as e:
        sys.exit(f"トークンの検証に失敗しました: HTTP {e.status} {e.detail}")
    if not me.get("is_admin"):
        log.warning("トークンのユーザー %s は管理者ではありません。見える範囲しか列挙できません", me.get("username"))
    os.makedirs(args.out_dir, exist_ok=True)
    col = Collector()

    def limited(it):
        return it[: args.limit] if args.limit else it

    # ユーザー一覧(ボット含む。PAT の持ち主の解決にも使う)
    user_list = try_list(col, "instance", "", "", "/users", {"order_by": "id", "sort": "asc"})
    users = {u["id"]: u for u in user_list}
    log.info("ユーザー: %d 件", len(users))

    # PAT(プロジェクト/グループアクセストークンのボット PAT も含む)
    pat_rows = {}
    if types & {"personal_access_token", "project_access_token", "group_access_token"}:
        pat_rows = collect_pats(col, users, types)
        log.info("PAT: %d 件", len(pat_rows))

    if types & {"ssh_key", "impersonation_token"}:
        run_parallel(limited(user_list), lambda u: process_user(col, u, types), args.workers, "users")

    if types & {"group_access_token", "group_deploy_token"}:
        groups = limited(try_list(col, "instance", "", "", "/groups",
                                  {"all_available": "true", "order_by": "id", "sort": "asc"}))
        log.info("グループ: %d 件", len(groups))
        run_parallel(groups, lambda g: process_group(col, g, types, pat_rows, users),
                     args.workers, "groups")

    project_types = {"project_access_token", "deploy_key", "project_deploy_token",
                     "pipeline_trigger_token", "cluster_agent_token"}
    seen_deploy_keys = set()
    if types & project_types:
        # 管理者なら全プロジェクト(アーカイブ済み含む)。keyset で 50,000 件制限を回避
        projects = []
        try:
            for p in gl.paginate("/projects", {"pagination": "keyset", "order_by": "id",
                                               "sort": "asc", "simple": "true"}):
                projects.append(p)
                if args.limit and len(projects) >= args.limit:
                    break
        except Exception as e:  # noqa: BLE001
            col.error("instance", "", "", e)
        log.info("プロジェクト: %d 件", len(projects))
        run_parallel(projects,
                     lambda p: process_project(col, p, types, pat_rows, users, seen_deploy_keys),
                     args.workers, "projects")

    if "deploy_key" in types and not args.limit:
        collect_orphan_deploy_keys(col, seen_deploy_keys)
    if "runner_token" in types:
        collect_runners(col, args.workers)
    if "oauth_application" in types:
        collect_oauth_apps(col)

    rows = [r for r in list(pat_rows.values()) + col.rows if r["key_type"] in types]
    if args.active_only:
        rows = [r for r in rows if r["status"] == "active"]
    rows.sort(key=lambda r: (ALL_TYPES.index(r["key_type"]), str(r["owner_path"]), str(r["key_id"])))

    write_csv(os.path.join(args.out_dir, "access_keys.csv"), rows, FIELDS)
    write_csv(os.path.join(args.out_dir, "errors.csv"), col.errors, ERROR_FIELDS)

    counts = Counter((r["key_type"], r["status"]) for r in rows)
    log.info("---- 集計 (key_type / status) ----")
    for kt in ALL_TYPES:
        per = {st: n for (k, st), n in counts.items() if k == kt}
        if per:
            log.info("  %-24s %s", kt, " ".join(f"{s}={n}" for s, n in sorted(per.items())))
    no_exp = sum(1 for r in rows if r["status"] == "active" and r["no_expiry"] is True)
    log.info("有効かつ無期限: %d 件 / 合計 %d 件 / エラー %d 件", no_exp, len(rows), len(col.errors))
    log.info("出力先: %s", os.path.abspath(args.out_dir))


if __name__ == "__main__":
    main()
