#!/usr/bin/env python3
"""
纯 GitHub REST API 推送工具 —— 绕开 github.com 网页与 git:// 协议。

适用场景：github.com 网页打不开 / git clone/push 超时，但 api.github.com 可达。

用法：
  export GH_TOKEN=ghp_xxxx
  python3 push_via_api.py --repo folia-ios --owner YOUR_NAME
"""
import argparse, base64, json, os, sys, urllib.request, urllib.error, time

API = "https://api.github.com"

def req(method, path, token, data=None, raw=False):
    url = path if path.startswith("http") else API + path
    body = None
    if data is not None:
        body = data if isinstance(data, bytes) else json.dumps(data).encode()
    r = urllib.request.Request(url, data=body, method=method)
    r.add_header("Authorization", "Bearer " + token)
    r.add_header("Accept", "application/vnd.github+json")
    r.add_header("X-GitHub-Api-Version", "2022-11-28")
    r.add_header("User-Agent", "folia-ios-push")
    if body is not None:
        r.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(r, timeout=60) as resp:
            payload = resp.read()
            return (json.loads(payload) if payload else {}), resp.status
    except urllib.error.HTTPError as e:
        detail = e.read().decode(errors="replace")[:400]
        return {"error": detail}, e.code

def whoami(token):
    d, s = req("GET", "/user", token)
    if s != 200:
        sys.exit(f"token 无效: {d}")
    return d["login"]

def create_repo(token, name, private=False):
    d, s = req("POST", "/user/repos", token, {
        "name": name, "private": private, "auto_init": False,
        "description": "Folia iOS port — WKWebView shell + Web Audio spectrum shim",
    })
    if s == 201:
        print(f"✅ 仓库已创建: {d['full_name']}")
        return d
    if s == 422 and "already exists" in str(d).lower():
        print("ℹ️  仓库已存在，继续推送")
        d2, s2 = req("GET", f"/repos/{whoami(token)}/{name}", token)
        return d2
    sys.exit(f"创建仓库失败 {s}: {d}")

def get_ref(token, owner, repo):
    d, s = req("GET", f"/repos/{owner}/{repo}/git/ref/heads/main", token)
    if s == 200:
        return d["object"]["sha"]
    d, s = req("GET", f"/repos/{owner}/{repo}/git/ref/heads/master", token)
    if s == 200:
        return d["object"]["sha"]
    return None

def create_blob(token, owner, repo, content_bytes):
    d, s = req("POST", f"/repos/{owner}/{repo}/git/blobs", token, {
        "content": base64.b64encode(content_bytes).decode(),
        "encoding": "base64",
    })
    if s not in (201, 200):
        sys.exit(f"blob 失败 {s}: {d}")
    return d["sha"]

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo", default="folia-ios")
    ap.add_argument("--owner", default=None, help="默认用 token 所属账号")
    ap.add_argument("--src", default="repo-stage")
    ap.add_argument("--private", action="store_true")
    ap.add_argument("--branch", default="main")
    args = ap.parse_args()

    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if not token:
        sys.exit("请先 export GH_TOKEN=ghp_xxx")

    login = whoami(token)
    owner = args.owner or login
    print(f"账号: {login}")

    repo_info = create_repo(token, args.repo, args.private)
    repo = repo_info["name"]

    # 收集文件
    files = []
    for root, dirs, names in os.walk(args.src):
        dirs[:] = [d for d in dirs if d not in (".git", "build")]
        for n in names:
            full = os.path.join(root, n)
            rel = os.path.relpath(full, args.src).replace(os.sep, "/")
            files.append((rel, full))
    files.sort()
    print(f"待推送文件: {len(files)}")

    # 逐个建 blob（带重试）
    tree_items = []
    for i, (rel, full) in enumerate(files, 1):
        with open(full, "rb") as f:
            content = f.read()
        for attempt in range(4):
            try:
                sha = create_blob(token, owner, repo, content)
                break
            except SystemExit:
                if attempt == 3: raise
                time.sleep(2 * (attempt + 1))
        tree_items.append({"path": rel, "mode": "100755" if rel.endswith(".sh") else "100644",
                           "type": "blob", "sha": sha})
        if i % 20 == 0 or i == len(files):
            print(f"  上传 {i}/{len(files)}")

    # 建 tree
    d, s = req("POST", f"/repos/{owner}/{repo}/git/trees", token, {"tree": tree_items})
    if s not in (201, 200):
        sys.exit(f"tree 失败 {s}: {d}")
    tree_sha = d["sha"]
    print(f"✅ tree: {tree_sha[:10]}")

    # 建 commit
    parent = get_ref(token, owner, repo)
    payload = {"message": "Folia iOS 移植：WKWebView 壳 + Web Audio 频谱适配层 + CI 构建",
               "tree": tree_sha, "parents": ([parent] if parent else [])}
    d, s = req("POST", f"/repos/{owner}/{repo}/git/commits", token, payload)
    if s not in (201, 200):
        sys.exit(f"commit 失败 {s}: {d}")
    commit_sha = d["sha"]

    # 更新 ref
    if parent:
        d, s = req("PATCH", f"/repos/{owner}/{repo}/git/refs/heads/{args.branch}", token, {
            "sha": commit_sha, "force": True})
    else:
        d, s = req("POST", f"/repos/{owner}/{repo}/git/refs", token, {
            "ref": f"refs/heads/{args.branch}", "sha": commit_sha})
    if s not in (201, 200):
        sys.exit(f"ref 失败 {s}: {d}")

    print()
    print("=" * 56)
    print(f"✅ 推送完成")
    print(f"   仓库: https://github.com/{owner}/{repo}")
    print(f"   提交: {commit_sha[:10]}")
    print(f"   Actions 会自动开始编译（macos-14）")
    print("=" * 56)
    print()
    print("注意：如果 Actions 没自动触发，访问下面地址手动开启：")
    print(f"   https://api.github.com/repos/{owner}/{repo}/actions/workflows/ios.yml/dispatches")

if __name__ == "__main__":
    main()
