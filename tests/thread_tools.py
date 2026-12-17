"""Targeted checks for the generated thread-rule helper tools."""
from pathlib import Path
from tempfile import TemporaryDirectory
import os
import subprocess

ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / "module/install/threads.sh").read_text()


def extract_heredoc(tag: str) -> str:
    marker = f"<< '{tag}'"
    start = SOURCE.index(marker)
    body_start = SOURCE.index("\n", start) + 1
    end = SOURCE.index(f"\n{tag}\n", body_start)
    body = SOURCE[body_start:end].rstrip()
    if body.endswith("\nmain"):
        body = body[:-len("\nmain")]
    return body + "\n"


def run_shell(script: str, stdin: str, env=None, timeout=20):
    with TemporaryDirectory(prefix="processgreat-thread-tool-") as td:
        path = Path(td) / "tool.sh"
        path.write_text(script)
        path.chmod(0o755)
        return subprocess.run(
            ["busybox", "sh", str(path)], input=stdin, text=True,
            capture_output=True, timeout=timeout, env=env, cwd=td,
        )


def test_batch_generator():
    with TemporaryDirectory(prefix="processgreat-batch-") as td:
        root = Path(td)
        conf = root / "applist.conf"
        conf.write_text(
            "# ==== 普通APP模板 开始 ====\n"
            "# #{{APP_NAME}}\n"
            "# {{PKG_NAME}}{Thread-*}=3-4\n"
            "# {{PKG_NAME}}=0-1\n"
            "# ==== 普通APP模板 结束 ====\n"
        )
        tool = extract_heredoc("TOOL_EOF")
        tool = tool.replace("/data/adb/modules/ProcessGreat", str(root))
        tool = tool.replace("\nenv_check\nload_templates_from_conf\nmain_menu\n", "\n")
        tool += "load_templates_from_conf\ngenerate_app_rule_batch\n"
        # Two package names share a prefix. Blank names fall back to package names.
        result = run_shell(tool, "com.example.reader com.example.readerpro\n\n2\n")
        assert result.returncode == 0, result.stderr + result.stdout
        generated = (root / "【生成的规则】.txt").read_text()
        assert "{{PKG_NAME}}" not in generated
        assert "com.example.reader{Thread-*}=3-4" in generated
        assert "com.example.readerpro{Thread-*}=3-4" in generated
        assert generated.count("com.example.reader=") == 1
        assert generated.count("com.example.readerpro=") == 1
        assert "\n\n# ==================" in generated or "readerpro" in generated


def test_auto_package_generator():
    with TemporaryDirectory(prefix="processgreat-auto-") as td:
        root = Path(td)
        conf = root / "applist.conf"
        conf.write_text(
            "com.example.reader=0-1\n"
            "# ==================APP=====================\n"
            "# ==== 普通APP模板 开始 ====\n"
            "# #{{APP_NAME}}\n"
            "# {{PKG_NAME}}{Thread-*}=3-4\n"
            "# {{PKG_NAME}}=0-1\n"
            "# ==== 普通APP模板 结束 ====\n"
        )
        fake_bin = root / "bin"
        fake_bin.mkdir()
        (fake_bin / "pm").write_text("#!/bin/sh\nprintf '%s\\n' package:com.example.reader package:com.example.readerpro\n")
        (fake_bin / "dumpsys").write_text("#!/bin/sh\necho 'application-label: Reader & Notes'\n")
        for f in fake_bin.iterdir():
            f.chmod(0o755)
        tool = extract_heredoc("PKG_EOF")
        tool = tool.replace("/data/adb/modules/ProcessGreat", str(root))
        tool += "main\n"
        env = os.environ.copy()
        env["PATH"] = str(fake_bin) + os.pathsep + env.get("PATH", "")
        result = run_shell(tool, "\n", env=env)
        assert result.returncode == 0, result.stderr + result.stdout
        output = conf.read_text()
        # Existing exact package is skipped, while the longer package is added.
        assert output.count("com.example.reader=0-1") == 1
        assert "com.example.readerpro{Thread-*}=3-4" in output
        assert "#Reader & Notes" in output
        assert output.count("com.example.readerpro=") == 1


if __name__ == "__main__":
    test_batch_generator()
    test_auto_package_generator()
    print("thread helper tools OK")
