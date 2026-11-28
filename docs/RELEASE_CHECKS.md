# 升级与中文输入验收

在能操作桌面的 Mac 上执行，记录两个版本的提交号、macOS 版本和输入法名称。以下目录只放示例配置和示例对话。保留同一个终端窗口，以便重复使用其中的变量。

## 从 v0.1.2 升级

在候选版的仓库根目录运行：

```sh
lab=$(mktemp -d -t TermHarborReview)
mkdir -p "$lab/source" "$lab/project" "$lab/claude/projects/demo" "$lab/codex" "$lab/grok"
git archive v0.1.2 | tar -x -C "$lab/source"
"$lab/source/packaging/build-app.sh" "$lab/old"
packaging/build-app.sh "$lab/candidate"

id=$(uuidgen)
sample="$lab/claude/projects/demo/$id.jsonl"
python3 - "$sample" "$id" "$lab/project" <<'PY'
import json, sys
from pathlib import Path
path, session, cwd = sys.argv[1:]
record = {"type": "user", "sessionId": session, "cwd": cwd,
          "message": {"role": "user", "content": "TermHarbor 升级示例"}}
Path(path).write_text(json.dumps(record) + "\n")
PY
shasum -a 256 "$sample" > "$lab/history.sha256"

launch_review() {
  env CLAUDE_CONFIG_DIR="$lab/claude" CODEX_HOME="$lab/codex" GROK_HOME="$lab/grok" \
    "$lab/$1/TermHarbor.app/Contents/MacOS/TermHarbor" --data-root "$lab/data"
}
launch_review old
```

1. 在旧版新增一份配置，名称填「升级示例」，CLI 选 Codex，启动器填 `/bin/cat`。打开一次终端页，用 Ctrl-D 退出 cat，再用 ⌘Q 退出此测试实例。
2. 在终端运行下面的命令。先保存旧配置；然后只在临时目录中模拟一个过期索引，再打开候选版。

```sh
cp "$lab/data/profiles.json" "$lab/before.json"
printf '%s\n' '{"version":-1,"files":{}}' > "$lab/data/history-cache.json"
launch_review candidate
```

3. 在候选版点击原配置，确认出现终端页。在 cat 中输入一行普通文字并按 Enter，应看到回显。此页还可用于下节的输入法检查。
4. 退出候选版，核对配置、索引和对话文件：

```sh
python3 - "$lab" <<'PY'
import json, sys
from pathlib import Path
lab = Path(sys.argv[1])
def profiles(path):
    return {p["id"]: (p["name"], p["cli"], p["entry"])
            for p in json.loads(path.read_text())["profiles"]}
before = profiles(lab / "before.json")
assert len(before) == 1 and next(iter(before.values())) == ("升级示例", "codex", "/bin/cat")
assert profiles(lab / "data/profiles.json") == before
cache = json.loads((lab / "data/history-cache.json").read_text())
assert any("TermHarbor 升级示例".lower() in (v.get("entry") or {}).get("searchText", "")
           for v in cache["files"].values())
print("旧配置匹配，历史可搜索")
PY
shasum -a 256 -c "$lab/history.sha256"
```

## 在真实输入法中选字

在上面的 cat 页中分别使用 macOS 注音和拼音。cat 会在收到整行后再输出一次，便于辨认何时提交。不要在执行命令的 shell 提示符下做多行粘贴检查。

| 操作 | 通过条件 |
| --- | --- |
| 组字并打开候选窗 | 候选窗在当前终端光标附近。换到下一行再试，候选窗跟到新位置。 |
| 用 Enter 确认组字 | 先按当前输入法的选字方式选中目标字，再测试 Enter。候选文字出现在当前行，还能在后面追加「，完成。」。此时 cat 尚未输出整行；再按一次 Enter，cat 才回显整行。 |
| 输入全角标点 | 核对逗号「，」和句号「。」均完整保留。 |
| 粘贴两行中文 | 粘贴「第一行」与「第二行」，中间一个换行，末尾不带换行。按 Enter 完成第二行后核对 cat 输出的两行。 |

仅有拼音或注音符号、尚未选中汉字时，Enter 可能提交这些符号。记录实际收到的文字，以及是否附带了回车。

### 自动终端检查

在上述候选版退出后，用一个新的空目录运行：

```sh
check=$(mktemp -d -t TermHarborTerminal)
"$lab/candidate/TermHarbor.app/Contents/MacOS/TermHarbor" \
  --terminal-check --data-root "$check/data" --report "$check/report"
```

结果在 `terminal-check-report.json` 中。此检查 会独立核对组字时程序收到的字节、候选定位矩形、全角标点和括号粘贴模式下的换行。该自动检查无法判断系统实际显示了哪一个候选字。

## 本次候选版的观察记录

在 macOS 27.2 的独立数据目录中，用 v0.1.2 的界面保存配置，然后用候选版打开同一配置。配置文件字节一致，替身程序在新开的终端页中收到键盘输入。替换临时索引后，候选版重新收录示例对话，原始记录的 SHA-256 一致。

系统繁体拼音和繁体注音都进行了逐键检查。组字期间按 Return，替身程序收到当前组字内容，没有额外的回车；结束组字后再单独按 Return 才收到回车。拼音输入的「，。」与两行中文粘贴均到达了终端。终端自检还验证了括号粘贴边界及选字定位矩形。

本次桌面记录只捕获到应用窗口，未捕获系统候选浮窗。在不同终端行目视核对两种输入法的实际浮窗位置，仍是发布前待验项。
