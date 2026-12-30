import hashlib
import io
import json
import os
import re
import tokenize
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile
from email.parser import Parser
from pathlib import Path

# packaging 隨測試堆疊一起進 venv（兩個 profile 的 wheelhouse 都帶了它）。缺席時
# WheelhouseClosureTests 會 skip 而不是 error —— 沒裝測試堆疊的機器本來就跑不了 pytest。
try:
    from packaging.requirements import Requirement
    from packaging.specifiers import SpecifierSet
    from packaging.utils import canonicalize_name
    from packaging.version import Version
except ImportError:  # pragma: no cover
    Requirement = None
    SpecifierSet = None
    canonicalize_name = None
    Version = None


PROJECT_DIR = Path(__file__).resolve().parents[1]
DEPLOY_DIR = PROJECT_DIR / "deploy"
COMMON_SH = DEPLOY_DIR / "lib" / "offline_common.sh"


def run_bash(script, env=None):
    merged = os.environ.copy()
    if env:
        merged.update(env)
    return subprocess.run(
        ["bash", "-c", script],
        cwd=str(PROJECT_DIR),
        env=merged,
        universal_newlines=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )


class OfflineDeployTests(unittest.TestCase):
    def setUp(self):
        self.temp_dir = Path(tempfile.mkdtemp(prefix="nssms-offline-test."))

    def tearDown(self):
        shutil.rmtree(str(self.temp_dir))

    def platform_env(self, version="18.04", glibc="2.27"):
        os_release = self.temp_dir / "os-release"
        os_release.write_text(
            'ID="ubuntu"\nVERSION_ID="{}"\n'.format(version), encoding="utf-8"
        )
        return {
            "NSSMS_TEST_OVERRIDES": "1",
            "NSSMS_OS_RELEASE_FILE": str(os_release),
            "NSSMS_ARCH_OVERRIDE": "arm64",
            "NSSMS_GLIBC_OVERRIDE": glibc,
        }

    def write_manifest(self, directory, filenames):
        lines = []
        for filename in filenames:
            path = directory / filename
            digest = hashlib.sha256(path.read_bytes()).hexdigest()
            lines.append("{}  {}\n".format(digest, filename))
        manifest = directory / "MANIFEST.txt"
        manifest.write_text("".join(lines), encoding="utf-8")
        return manifest

    def test_detects_bionic_profile(self):
        proc = run_bash(
            '. "{}"; nssms_detect_profile "{}"; '
            'printf "%s|%s" "$NSSMS_PROFILE_ID" "$NSSMS_GLIBC"'.format(
                COMMON_SH, DEPLOY_DIR / "platforms"
            ),
            env=self.platform_env(),
        )
        self.assertEqual(proc.returncode, 0, proc.stdout)
        self.assertTrue(proc.stdout.endswith("ubuntu-18.04-arm64|2.27"))

    def test_detects_jammy_profile(self):
        proc = run_bash(
            '. "{}"; nssms_detect_profile "{}"; printf "%s" "$NSSMS_PROFILE_ID"'.format(
                COMMON_SH, DEPLOY_DIR / "platforms"
            ),
            env=self.platform_env(version="22.04", glibc="2.35"),
        )
        self.assertEqual(proc.returncode, 0, proc.stdout)
        self.assertTrue(proc.stdout.endswith("ubuntu-22.04-arm64"))

    def test_rejects_unknown_platform(self):
        proc = run_bash(
            '. "{}"; nssms_detect_profile "{}"'.format(
                COMMON_SH, DEPLOY_DIR / "platforms"
            ),
            env=self.platform_env(version="20.04", glibc="2.31"),
        )
        self.assertEqual(proc.returncode, 6)
        self.assertIn("不支援的平台", proc.stdout)

    def test_rejects_detection_override_outside_test_mode(self):
        env = self.platform_env()
        env.pop("NSSMS_TEST_OVERRIDES")
        proc = run_bash(
            '. "{}"; nssms_detect_profile "{}"'.format(
                COMMON_SH, DEPLOY_DIR / "platforms"
            ),
            env=env,
        )
        self.assertEqual(proc.returncode, 6)
        self.assertIn("override 只允許測試使用", proc.stdout)

    def test_manifest_works_with_bionic_mawk_and_requires_every_payload(self):
        (self.temp_dir / "one.deb").write_bytes(b"one")
        manifest = self.write_manifest(self.temp_dir, ["one.deb"])
        good = run_bash(
            '. "{}"; nssms_verify_flat_manifest "{}" "{}" "*.deb" debs'.format(
                COMMON_SH, self.temp_dir, manifest
            )
        )
        self.assertEqual(good.returncode, 0, good.stdout)

        (self.temp_dir / "unlisted.deb").write_bytes(b"two")
        bad = run_bash(
            '. "{}"; nssms_verify_flat_manifest "{}" "{}" "*.deb" debs'.format(
                COMMON_SH, self.temp_dir, manifest
            )
        )
        self.assertEqual(bad.returncode, 4)
        self.assertIn("數量不一致", bad.stdout)

    def test_manifest_accepts_relative_asset_paths(self):
        relative_dir = os.path.relpath(str(self.temp_dir), str(PROJECT_DIR))
        (self.temp_dir / "one.deb").write_bytes(b"one")
        self.write_manifest(self.temp_dir, ["one.deb"])
        proc = run_bash(
            '. "{}"; nssms_verify_flat_manifest "{}" "{}/MANIFEST.txt" "*.deb" debs'.format(
                COMMON_SH, relative_dir, relative_dir
            )
        )
        self.assertEqual(proc.returncode, 0, proc.stdout)

    def test_manifest_rejects_malformed_non_comment_line(self):
        (self.temp_dir / "one.deb").write_bytes(b"one")
        manifest = self.write_manifest(self.temp_dir, ["one.deb"])
        with manifest.open("a", encoding="utf-8") as stream:
            stream.write("this is not a checksum entry\n")
        proc = run_bash(
            '. "{}"; nssms_verify_flat_manifest "{}" "{}" "*.deb" debs'.format(
                COMMON_SH, self.temp_dir, manifest
            )
        )
        self.assertEqual(proc.returncode, 4)
        self.assertIn("格式錯誤", proc.stdout)

    def test_both_profile_payloads_match_their_manifests(self):
        for profile in ("ubuntu-18.04-arm64", "ubuntu-22.04-arm64"):
            debs = DEPLOY_DIR / "platforms" / profile / "debs"
            proc = run_bash(
                '. "{}"; nssms_verify_flat_manifest "{}" "{}" "*.deb" "{}"'.format(
                    COMMON_SH, debs, debs / "MANIFEST.txt", profile
                )
            )
            self.assertEqual(proc.returncode, 0, proc.stdout)

    def test_tmux_profile_override_cannot_cross_os(self):
        proc = subprocess.run(
            [
                "bash",
                str(DEPLOY_DIR / "install_tmux_offline.sh"),
                "--check-only",
                "--profile-dir",
                str(DEPLOY_DIR / "platforms" / "ubuntu-22.04-arm64"),
            ],
            cwd=str(PROJECT_DIR),
            env=dict(os.environ, **self.platform_env()),
            universal_newlines=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        self.assertEqual(proc.returncode, 6)
        self.assertIn("指定 profile 與本機不符", proc.stdout)

    def test_missing_tmux_returns_5_when_bionic_payload_is_installable(self):
        notmux = self.temp_dir / "notmux-bin"
        notmux.mkdir()
        for directory in ("/usr/bin", "/bin", "/usr/sbin", "/sbin"):
            for source in Path(directory).glob("*"):
                if source.name == "tmux" or (not source.exists() and not source.is_symlink()):
                    continue
                target = notmux / source.name
                if not target.exists():
                    try:
                        target.symlink_to(source)
                    except OSError:
                        pass

        env = dict(os.environ, **self.platform_env())
        env["PATH"] = str(notmux)
        proc = subprocess.run(
            [
                "bash",
                str(DEPLOY_DIR / "install_tmux_offline.sh"),
                "--check-only",
            ],
            cwd=str(PROJECT_DIR),
            env=env,
            universal_newlines=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        self.assertEqual(proc.returncode, 5, proc.stdout)
        self.assertIn("profile 與 deb 均可安裝", proc.stdout)

    def test_rootless_install_mode_is_rejected_without_writing_home(self):
        fake_home = self.temp_dir / "rootless-home"
        fake_home.mkdir()
        env = dict(os.environ, **self.platform_env())
        env["HOME"] = str(fake_home)
        proc = subprocess.run(
            [
                "bash",
                str(DEPLOY_DIR / "install_tmux_offline.sh"),
                "--user-local",
            ],
            cwd=str(PROJECT_DIR),
            env=env,
            universal_newlines=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        self.assertEqual(proc.returncode, 2, proc.stdout)
        self.assertEqual(list(fake_home.iterdir()), [])

    def _fake_python36(self):
        """假的船端 3.6 直譯器。

        版本查詢一律回答 3.6，其餘（例如 lib/wheel_compat.py 這種真的要執行的腳本）
        轉交給真實的 python3。preflight 現在會拿 wheelhouse 去比對直譯器版本，
        只會回答版本的殼子已經不夠用了 —— 但「假裝是 3.6」這個測試意圖不變：
        目標版本是由 --py 明確傳給 checker 的，不是由執行它的直譯器決定。
        """
        fake_python = self.temp_dir / "python3"
        fake_python.write_text(
            "#!/usr/bin/env bash\n"
            "case \"${2:-}\" in\n"
            "  *base_prefix*) exit 0 ;;\n"
            "  *join*) printf '3.6.15\\n'; exit 0 ;;\n"
            "  *cp\\%d\\%d*) printf 'cp36\\n'; exit 0 ;;\n"
            "  *version_info\\[:2\\]*) printf '3.6\\n'; exit 0 ;;\n"
            "esac\n"
            "for a in \"$@\"; do\n"
            "  case \"$a\" in *.py) exec /usr/bin/env python3 \"$@\" ;; esac\n"
            "done\n"
            "exit 1\n",
            encoding="utf-8",
        )
        fake_python.chmod(0o755)
        return fake_python

    def _require_offline_wheels(self):
        """輪子不在場就 skip —— 乾淨 clone / CI 上 preflight 必定缺件。

        與同檔 test_real_*_wheelhouse_matches_* 同一條規則:*.whl 不納入版控(見
        .gitignore),沒被 SFTP 派送到本機是正常狀態,不該變成測試失敗。輪子在場的
        開發機與船上照樣跑完整的 preflight,守門強度不變。
        """
        needed = (
            DEPLOY_DIR / "platforms" / "ubuntu-18.04-arm64" / "wheelhouse",
            DEPLOY_DIR / "virtualenv_wheels",
        )
        missing = [d for d in needed if not any(d.glob("*.whl"))]
        if missing:
            self.skipTest("離線輪子未派送到本機(*.whl 不納入版控):{}".format(
                ", ".join(str(d) for d in missing)))

    def _check_only_as_bionic(self, fake_home):
        """以假的 3.6 直譯器 + 假造的 Bionic 身分跑一次唯讀 --check-only。"""
        self._require_offline_wheels()
        env = dict(os.environ, **self.platform_env())
        env["HOME"] = str(fake_home)
        return subprocess.run(
            [
                "bash",
                str(DEPLOY_DIR / "deploy_offline.sh"),
                "--check-only",
                "--python",
                str(self._fake_python36()),
            ],
            cwd=str(PROJECT_DIR),
            env=env,
            universal_newlines=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )

    def test_deploy_check_only_accepts_preinstalled_python36_and_is_read_only(self):
        fake_home = self.temp_dir / "home"
        fake_home.mkdir()
        proc = self._check_only_as_bionic(fake_home)
        self.assertEqual(proc.returncode, 0, proc.stdout)
        self.assertIn("cp36；船端預安裝", proc.stdout)
        self.assertNotIn("portable Python", proc.stdout)
        self.assertEqual(list(fake_home.iterdir()), [])

    def test_virtualenv_bootstrap_rejects_an_active_venv_before_pip_user(self):
        """WH102-3 的實際失敗：venv 內的 pip --user 必定不可見，應提早說明原因。"""
        fake_python = self.temp_dir / "venv-python"
        calls = self.temp_dir / "python.calls"
        fake_python.write_text(
            "#!/usr/bin/env bash\n"
            "printf '%s\\n' \"$*\" >> \"${CALLS_FILE}\"\n"
            "case \"$*\" in *base_prefix*) exit 1 ;; esac\n"
            "exit 0\n",
            encoding="utf-8",
        )
        fake_python.chmod(0o755)
        env = dict(os.environ)
        env.update({"PYTHON_BIN": str(fake_python), "CALLS_FILE": str(calls)})

        proc = subprocess.run(
            ["bash", str(DEPLOY_DIR / "install_virtualenv_offline.sh")],
            cwd=str(PROJECT_DIR),
            env=env,
            universal_newlines=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )

        self.assertEqual(proc.returncode, 1, proc.stdout)
        self.assertIn("位於虛擬環境", proc.stdout)
        self.assertNotIn("-m pip install", calls.read_text(encoding="utf-8"))

    def test_rejects_unsafe_venv_target_before_preflight(self):
        proc = subprocess.run(
            [
                "bash",
                str(DEPLOY_DIR / "deploy_offline.sh"),
                "--check-only",
                "--venv",
                "/",
            ],
            cwd=str(PROJECT_DIR),
            env=dict(os.environ, **self.platform_env()),
            universal_newlines=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        self.assertEqual(proc.returncode, 2)
        self.assertIn("拒絕把重要目錄當成 venv", proc.stdout)

    def test_test_runs_do_not_write_transcripts_into_project_logs(self):
        """測試跑的 deploy_offline.sh 不可以把記錄留在專案的 logs/。

        WH102-2 的實際困擾：船上的 logs/ 出現一份平台寫著 ubuntu-18.04 的部署記錄，
        看起來像是「Jammy 被認成 Bionic」，其實是這支測試用 NSSMS_TEST_OVERRIDES 假造
        Bionic 跑出來的產物 —— 而那個目錄會被 fleet log 收走上傳。
        """
        def snapshot():
            found = set()
            for logs_dir in (PROJECT_DIR / "logs", DEPLOY_DIR / "logs"):
                if logs_dir.is_dir():
                    found |= set(logs_dir.glob("deploy_offline_*.log"))
            return found
        before = snapshot()
        fake_home = self.temp_dir / "home"
        fake_home.mkdir()
        proc = self._check_only_as_bionic(fake_home)
        self.assertEqual(proc.returncode, 0, proc.stdout)
        # 這一條路徑確實會開記錄檔（船上那份就是這樣來的），所以它真的在測東西。
        self.assertIn("完整終端記錄", proc.stdout)
        after = snapshot()
        self.assertEqual(
            set(), after - before,
            "測試留下了 {}；記錄應該寫到暫存目錄".format(sorted(p.name for p in after - before)))

    def test_deploy_logs_live_under_deploy_logs_not_project_logs(self):
        """部署的記錄與報告放 deploy/logs/,不和 sftp 傳輸的 D_/U_*.csv(專案根目錄 logs/)混放。

        三個寫入者都要一起搬:只搬一個,另外兩份報告就還留在舊目錄,而 scheduler 的
        cleanup_rules.json(sftp-health-reports)只會掃其中一個地方。
        """
        source = (DEPLOY_DIR / "deploy_offline.sh").read_text(encoding="utf-8")
        self.assertIn('local dir="${SCRIPT_DIR}/logs"', source)
        self.assertNotIn('"${PROJECT_DIR}/logs"', source)
        health = (DEPLOY_DIR / "health_check.py").read_text(encoding="utf-8")
        self.assertIn('log_dir = SCRIPT_DIR / "logs"', health)
        self.assertNotIn('PROJECT_DIR / "logs"', health)
        import importlib.util
        spec = importlib.util.spec_from_file_location(
            "_ahc_for_paths", str(DEPLOY_DIR / "automation_health_check.py"))
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        self.assertEqual(module.REPORT_DIR, DEPLOY_DIR.resolve() / "logs")

    def test_release_has_no_portable_python_payload_contract(self):
        source = (DEPLOY_DIR / "deploy_offline.sh").read_text(encoding="utf-8")
        self.assertNotIn("install_python_offline", source)
        self.assertNotIn("assets/common/python", source)
        self.assertFalse((DEPLOY_DIR / "install_python_offline.sh").exists())


class WheelCompatTests(unittest.TestCase):
    """wheel_compat.py 的守門契約。

    這支守門存在的理由是一次真實事故的重現：Bionic（py3.6 / glibc 2.27）對著 cp310 +
    manylinux_2_34 的 wheelhouse 跑 --check-only 會回 0，宣稱全部通過，然後在階段 B 的
    pip 才失敗 —— 而階段 A 已經改完 systemd / sudoers / tmux。更糟的是沒裝完的 venv 會讓
    兩支 OTA 腳本的 `[ -x $VENV_PY ]` 守門失效（venv 在、paramiko 不在），那條船就失去
    唯一的下載路徑。所以下面每一項都在測「不相容時必須非 0」，而不是只測正向。
    """

    RUNTIME = ["paramiko", "bcrypt", "cryptography", "pynacl", "cffi", "pycparser"]

    def setUp(self):
        self.temp_dir = Path(tempfile.mkdtemp(prefix="nssms-wheelcompat-test."))
        self.wh = self.temp_dir / "wheelhouse"
        self.wh.mkdir()

    def tearDown(self):
        shutil.rmtree(str(self.temp_dir))

    def touch(self, *filenames):
        for name in filenames:
            (self.wh / name).write_bytes(b"not-a-real-wheel")

    def check(self, glibc, py_ver, arch="aarch64", required=None, wheelhouse=None):
        """直接呼叫 check()，才能對任意 (python, glibc, arch) 組合斷言。

        走 subprocess 只能測到「跑測試的那個直譯器」，而這支守門的重點正是「別的平台」。
        """
        import importlib.util

        spec = importlib.util.spec_from_file_location(
            "wheel_compat", str(DEPLOY_DIR / "lib" / "wheel_compat.py")
        )
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        target = str(self.wh if wheelhouse is None else wheelhouse)
        rc, problems, _found = module.check(
            target, glibc,
            self.RUNTIME if required is None else required,
            py_ver, arch,
        )
        return rc, "\n".join(problems)

    # --- 正向：兩個 profile 各自的真實 wheelhouse 都要過 ---------------------

    def test_real_virtualenv_wheels_manifest_matches_directory(self):
        """virtualenv bootstrap 輪子的 manifest 必須與目錄一致。

        它是船上每一個 venv 的前提，而 OTA 走 SFTP —— 少送或截斷一個檔的話，失敗會晚到
        pip 解析相依那一刻才浮出來。這一項守的是「manifest 與實際檔案同步」；deploy 端的
        preflight 另外會在需要 bootstrap 時做 sha256 校驗。

        *.whl 不納入版控（見 .gitignore），所以輪子不在場時 skip —— 那是乾淨 clone 的
        正常狀態，不該讓它變成測試失敗。
        """
        directory = DEPLOY_DIR / "virtualenv_wheels"
        manifest = directory / "MANIFEST.txt"
        self.assertTrue(manifest.is_file(),
                        "{} 不存在；preflight 少了一道校驗".format(manifest))
        listed = {}
        for line in manifest.read_text(encoding="utf-8").splitlines():
            if line.startswith("#") or not line.strip():
                continue
            digest, name = line.split()
            listed[name] = digest
        self.assertTrue(listed, "manifest 沒有列出任何 wheel")

        on_disk = sorted(p.name for p in directory.glob("*.whl"))
        if not on_disk:
            self.skipTest("virtualenv_wheels 未派送到本機（*.whl 不納入版控）")
        self.assertEqual(sorted(listed), on_disk,
                         "manifest 與目錄內容不一致（重建後忘了更新 MANIFEST？）")
        for name, digest in listed.items():
            actual = hashlib.sha256((directory / name).read_bytes()).hexdigest()
            self.assertEqual(digest, actual, "{} 的 sha256 不符".format(name))

    def test_real_jammy_wheelhouse_matches_cp310(self):
        wh = DEPLOY_DIR / "platforms" / "ubuntu-22.04-arm64" / "wheelhouse"
        if not any(wh.glob("*.whl")):
            self.skipTest("Jammy wheelhouse 未派送到本機（*.whl 不納入版控）")
        rc, out = self.check("2.35", (3, 10), wheelhouse=wh)
        self.assertEqual(rc, 0, out)

    def test_real_bionic_wheelhouse_matches_cp36(self):
        wh = DEPLOY_DIR / "platforms" / "ubuntu-18.04-arm64" / "wheelhouse"
        if not any(wh.glob("*.whl")):
            self.skipTest("Bionic wheelhouse 未派送到本機（*.whl 不納入版控）")
        rc, out = self.check("2.27", (3, 6), wheelhouse=wh)
        self.assertEqual(rc, 0, out)

    def test_pure_python_wheels_are_always_compatible(self):
        self.touch(
            "paramiko-3.5.1-py3-none-any.whl",
            "pycparser-2.21-py2.py3-none-any.whl",
        )
        rc, out = self.check("2.27", (3, 6), required=["paramiko", "pycparser"])
        self.assertEqual(rc, 0, out)

    # --- 反向：這些都是實際踩過或差一步就會踩到的 ---------------------------

    def test_cp310_wheel_rejected_on_py36(self):
        self.touch("cffi-2.1.0-cp310-cp310-manylinux2014_aarch64.whl")
        rc, out = self.check("2.27", (3, 6), required=[])
        self.assertEqual(rc, 6, out)
        self.assertIn("只適用 Python 3.10", out)

    def test_newer_glibc_wheel_rejected_on_bionic(self):
        # 這正是 Jammy 那三個輪子（bcrypt / cryptography / pynacl）在 Bionic 上的下場。
        self.touch("cryptography-49.0.0-cp39-abi3-manylinux_2_34_aarch64.whl")
        rc, out = self.check("2.27", (3, 6), required=[])
        self.assertEqual(rc, 6, out)
        self.assertIn("glibc >= 2.34", out)

    def test_abi3_wheel_rejected_when_interpreter_too_old(self):
        self.touch("bcrypt-5.0.0-cp39-abi3-manylinux_2_17_aarch64.whl")
        rc, out = self.check("2.27", (3, 6), required=[])
        self.assertEqual(rc, 6, out)
        self.assertIn("abi3", out)

    def test_abi3_wheel_accepted_when_interpreter_newer(self):
        # abi3 的語意是「>= 這個版本」，不能當成必須相等，否則 Jammy 會誤擋自己的輪子。
        self.touch("bcrypt-5.0.0-cp39-abi3-manylinux_2_17_aarch64.whl")
        rc, out = self.check("2.35", (3, 10), required=["bcrypt"])
        self.assertEqual(rc, 0, out)

    def test_multiple_platform_tags_take_the_loosest(self):
        # 同一個 wheel 宣告多個平台標籤時，只要**任一個**滿足就裝得起來。
        self.touch(
            "coverage-7.15.2-cp36-cp36m-manylinux2014_aarch64."
            "manylinux_2_17_aarch64.manylinux_2_28_aarch64.whl"
        )
        rc, out = self.check("2.27", (3, 6), required=["coverage"])
        self.assertEqual(rc, 0, out)

    def test_wrong_architecture_rejected(self):
        self.touch("cffi-1.15.1-cp36-cp36m-manylinux2014_x86_64.whl")
        rc, out = self.check("2.27", (3, 6), required=[], arch="aarch64")
        self.assertEqual(rc, 6, out)
        self.assertIn("架構是", out)

    def test_debian_arch_naming_is_not_used_for_wheel_tags(self):
        # dpkg 說 arm64、wheel 標籤說 aarch64。拿前者來比會把每個輪子都誤判成不相容，
        # 這個 bug 在開發時真的發生過（Jammy 自己的 17 個輪子全被擋）。
        self.touch("cffi-1.15.1-cp36-cp36m-manylinux2014_aarch64.whl")
        rc, out = self.check("2.27", (3, 6), required=["cffi"], arch="arm64")
        self.assertEqual(rc, 6, out)
        source = (DEPLOY_DIR / "lib" / "wheel_compat.py").read_text(encoding="utf-8")
        self.assertIn("platform.machine()", source)
        self.assertNotIn("print-architecture", source)

    def test_empty_wheelhouse_is_rejected(self):
        rc, out = self.check("2.27", (3, 6))
        self.assertEqual(rc, 4, out)
        self.assertIn("沒有任何 .whl", out)

    def test_missing_wheelhouse_is_rejected(self):
        rc, out = self.check("2.27", (3, 6), wheelhouse=self.temp_dir / "nope")
        self.assertEqual(rc, 4, out)

    def test_missing_required_runtime_package_is_rejected(self):
        # 輪子全都相容，但少了 paramiko —— pip 會失敗，而失敗點在階段 B。
        self.touch("bcrypt-4.0.1-cp36-abi3-manylinux_2_17_aarch64.whl")
        rc, out = self.check("2.27", (3, 6))
        self.assertEqual(rc, 4, out)
        self.assertIn("paramiko", out)

    def test_package_name_normalisation(self):
        # 檔名是 typing_extensions，需求寫 typing-extensions，必須視為同一個（PEP 503）。
        self.touch("typing_extensions-4.1.1-py3-none-any.whl")
        rc, out = self.check("2.27", (3, 6), required=["typing-extensions"])
        self.assertEqual(rc, 0, out)

    def test_guard_itself_runs_on_python36(self):
        """守門不能用它要守的那個平台跑不動的語法寫。

        只看**程式碼**，不看註解 —— 檔頭刻意把這些寫法列成「不要用」的清單，
        整檔搜字串會被自己的說明文件誤判。
        """
        raw = (DEPLOY_DIR / "lib" / "wheel_compat.py").read_text(encoding="utf-8")
        code = "\n".join(
            line for line in raw.splitlines()
            if not line.lstrip().startswith("#")
        )
        self.assertNotIn("from __future__ import annotations", code)
        self.assertNotIn("dataclass", code)
        for token in ("list[", "dict[", "tuple[", "set["):
            self.assertNotIn(token, code, "PEP 585 泛型在 3.6 求值會 TypeError")


class ShipInterpreterCompatTests(unittest.TestCase):
    """跑在船端直譯器上的程式必須維持 Python 3.6 相容。

    Bionic 的船端只有 python3.6.9（沒有任何 3.7+），而下面這些檔案**不是**用專案 venv
    跑就是用系統 python3 跑，兩者在 Bionic 上都是 3.6：

      * deploy/automation_health_check.py — 系統 python3（README 明示「使用系統 python3
        即可」），所以連 backport 都補不了，只能用標準庫。
      * deploy/health_check.py — venv 的 python，而 Bionic 的 venv 是 3.6。
      * deploy/lib/wheel_compat.py — preflight 守門，用船端直譯器執行。

    這一項用靜態掃描而不是真的跑 3.6：CI 與開發機是 3.10，跑不出 3.6 的行為。掃描抓不到
    全部（例如某些只在特定分支才執行的新 API），但 `from __future__ import annotations`、
    `dataclasses`、PEP 585/604 這幾類是實際踩過的，值得釘死。
    """

    # 【為什麼是「全掃 + 具名豁免」而不是白名單】這裡原本是一張三個檔的清單。清單只保護
    # 「當時想到的檔」，新增的檔預設落在保護之外 —— monitor/{log_monitor,tui}.py、
    # run_selected_transfers.py、pack_upload.py 全部是 3.7+，而清單上那三個檔一路綠燈。
    # 在 Bionic 開發機（192.168.6.230）上實測才發現那四支一個都 import 不起來。
    # 反過來以「船側目錄全掃、例外要具名並寫理由」為預設。
    VENV_PYTHON_DIRS = (".", "monitor", "deploy", "deploy/lib", "tests")

    # 由**系統 python3** 執行的檔：它不在任何 venv 裡，wheelhouse 補不到它身上，所以連
    # 「有 backport 就能用」的東西也不行（README 明示 automation_health_check.py 用系統
    # python3 即可）。
    SYSTEM_PYTHON_FILES = (
        "deploy/automation_health_check.py",
        # deploy_offline.sh 以 $PYTHON_BIN(系統 python3)執行,在階段 A、venv 建好之前。
        "deploy/booster_integrity.py",
        # scheduler 的 dashboard(系統 python3)用 importlib 載入它解析傳輸量。
        "monitor/transfer_bytes.py",
    )

    # 明確豁免、可以不維持 3.6 相容的檔，以及理由。空的也要留著這個機制：新增 3.7+ 的檔
    # 時要逼出一次有意識的決定，而不是等到船上才發現。
    EXEMPT = {}

    # 可以靠 per-profile wheelhouse 補上的標準庫 backport：套件名 → (token 樣式, 版本)。
    # 只有 venv 執行的檔可以用，而且**必須**確認 Bionic 的 wheelhouse 真的帶了那個輪子
    # —— 否則就是「程式碼假設有、離線包沒帶」，在船上才炸。
    BACKPORTED = {
        "dataclasses": (("from dataclasses import", "import dataclasses"), "3.7"),
    }

    BIONIC_WHEELHOUSE_MANIFEST = (
        "deploy/platforms/ubuntu-18.04-arm64/wheelhouse/MANIFEST.txt"
    )

    # (樣式, 說明, 需要的版本) —— 這些是**任何 backport 都補不了**的（語法或標準庫 API）。
    FORBIDDEN = (
        ("from __future__ import annotations", "3.6 沒有這個 future，SyntaxError", "3.7"),
        ("capture_output=", "subprocess 的 capture_output= 是 3.7", "3.7"),
        ("text=True", "subprocess 的 text= 是 3.7（用 universal_newlines=）", "3.7"),
        (".fromisoformat(", "datetime.fromisoformat 是 3.7", "3.7"),
        ("shlex.join(", "shlex.join 是 3.8", "3.8"),
        ("cached_property", "functools.cached_property 是 3.8", "3.8"),
        (".removeprefix(", "str.removeprefix 是 3.9", "3.9"),
        (".removesuffix(", "str.removesuffix 是 3.9", "3.9"),
        # 比對 import 形式而不是裸字串 "zoneinfo":後者會誤中
        # /usr/share/zoneinfo/ 這種路徑(automation_health_check 的時區退路就用到)。
        ("import zoneinfo", "zoneinfo 是 3.9", "3.9"),
        ("from zoneinfo import", "zoneinfo 是 3.9", "3.9"),
        # mock 的 Call.args / Call.kwargs 是 3.8。3.6 上不會 AttributeError ——
        # Call.__getattr__ 會回一個名叫 args 的**子 Call**,於是斷言比較的是兩個不相干
        # 的東西(靜默假通過),或是拿字串去索引 tuple 而 TypeError。兩種都在 230 上實測過。
        (".call_args.args", "mock 的 Call.args 是 3.8（用 call_args[0]）", "3.8"),
        (".call_args.kwargs", "mock 的 Call.kwargs 是 3.8（用 call_args[1]）", "3.8"),
        ("].args[", "mock 的 Call.args 是 3.8（用 call_args_list[n][0]）", "3.8"),
        # 不是 Python 版本而是 ncurses:18.04 的 mouse v1 沒有 BUTTON5_*,
        # 3.6 的 curses 因此不匯出它。tui.py 用 getattr 取值,測試也必須跟著退讓。
        ("curses.BUTTON5_", "Bionic 的 curses 沒有 BUTTON5_*（用 getattr 取）", "ncurses v2"),
    )

    PEP585_BUILTINS = {"list", "dict", "tuple", "set", "frozenset", "type"}

    def _ship_side_files(self):
        """所有必須維持 3.6 相容的船側 .py（相對專案根目錄）。"""
        found = []
        for sub in self.VENV_PYTHON_DIRS:
            directory = PROJECT_DIR / sub
            if not directory.is_dir():
                continue
            for path in sorted(directory.glob("*.py")):
                rel = path.relative_to(PROJECT_DIR).as_posix()
                if rel not in self.EXEMPT:
                    found.append(rel)
        for rel in self.SYSTEM_PYTHON_FILES:
            if rel not in found and rel not in self.EXEMPT:
                found.append(rel)
        return found

    def _bionic_wheelhouse_names(self):
        """Bionic wheelhouse 帶了哪些套件（讀 MANIFEST 而不是掃目錄）。

        *.whl 不納入版控（見 .gitignore），乾淨 clone 上目錄是空的 —— 只有 MANIFEST.txt
        是版控過的事實，所以契約要對它斷言。
        """
        manifest = PROJECT_DIR / self.BIONIC_WHEELHOUSE_MANIFEST
        names = set()
        if not manifest.is_file():
            return names
        for line in manifest.read_text(encoding="utf-8").splitlines():
            if not line.endswith(".whl"):
                continue
            filename = line.split()[-1]
            names.add(filename.split("-")[0].lower().replace("_", "-"))
        return names

    def test_scan_finds_the_known_ship_side_files(self):
        """掃描壞掉時清單會變空，而空清單會讓底下每一項都「通過」。"""
        found = self._ship_side_files()
        self.assertTrue(found, "船側 .py 掃描結果是空的（目錄結構變了？）")
        for anchor in ("deploy/automation_health_check.py", "monitor/tui.py",
                       "downloader.py", "pack_upload.py"):
            self.assertIn(anchor, found, "{} 應該在守門範圍內".format(anchor))
        for rel in self.EXEMPT:
            self.assertTrue((PROJECT_DIR / rel).is_file(),
                            "豁免清單上的 {} 已不存在，請把該項一起刪掉".format(rel))

    def test_system_python_files_reject_even_backportable_imports(self):
        """系統 python3 那一層不能靠 wheelhouse 救 —— dataclasses 之類一律不行。"""
        for path in self.SYSTEM_PYTHON_FILES:
            code = self._code_lines(path)
            for pkg, (tokens, ver) in self.BACKPORTED.items():
                for token in tokens:
                    self.assertNotIn(
                        token, code,
                        "{}：用了 {}（需要 {}）。這支由**系統 python3** 執行，"
                        "不在 venv 裡，wheelhouse 的 {} backport 補不到它身上。".format(
                            path, token, ver, pkg),
                    )

    def test_backported_imports_are_actually_in_the_bionic_wheelhouse(self):
        """用了 backport 的檔，離線包就必須真的帶那個輪子。

        這正是實際踩到的形狀：四支工具 import dataclasses，而 Bionic 的 wheelhouse 沒帶
        —— 在開發機（3.10 內建 dataclasses）上完全看不出來，只有到 Bionic 才
        ModuleNotFoundError。
        """
        shipped = self._bionic_wheelhouse_names()
        for path in self._ship_side_files():
            code = self._code_lines(path)
            for pkg, (tokens, ver) in self.BACKPORTED.items():
                if not any(token in code for token in tokens):
                    continue
                self.assertIn(
                    pkg.lower(), shipped,
                    "{} 用了 {}（3.6 沒有，需要 {}），但 {} 沒列出該輪子。"
                    "請把 backport 放進 Bionic 的 wheelhouse 並補進 MANIFEST，"
                    "或改寫掉這個相依。".format(
                        path, pkg, ver, self.BIONIC_WHEELHOUSE_MANIFEST),
                )

    def _code_lines(self, path):
        """只留下**會被求值的程式**：去掉註解，也把字串字面值挖空。

        兩者都是「寫得出禁用寫法、但 3.6 不會因此爆炸」的地方，而檔案裡偏偏都有：
        檔頭把禁用清單寫成註解，tests/ 底下的守門本身還把同一批 token 寫成斷言字串
        （FORBIDDEN 那張表、`self.assertNotIn("from __future__ import annotations", ...)`）。
        不挖空的話，把 tests/ 納入掃描範圍的第一件事就是守門判自己有罪。

        位置保留式的挖空（同長度空白覆蓋）而不是丟掉 token：底下比對的是
        `"text=True"`、`"from dataclasses import"` 這種**跨 token** 的子字串，
        重新組裝 token 會把它們拆散。
        """
        raw = (PROJECT_DIR / path).read_text(encoding="utf-8")
        lines = raw.splitlines(True)
        blankable = set([tokenize.STRING, tokenize.COMMENT])
        # 3.12 起 f-string 會拆成 FSTRING_START/MIDDLE/END，中段才是內容。
        middle = getattr(tokenize, "FSTRING_MIDDLE", None)
        if middle is not None:
            blankable.add(middle)
        for token in tokenize.generate_tokens(io.StringIO(raw).readline):
            if token.type not in blankable:
                continue
            (start_row, start_col), (end_row, end_col) = token.start, token.end
            for row in range(start_row, end_row + 1):
                line = lines[row - 1]
                body = line.rstrip("\r\n")
                begin = start_col if row == start_row else 0
                finish = end_col if row == end_row else len(body)
                lines[row - 1] = line[:begin] + " " * (finish - begin) + line[finish:]
        return "".join(lines)

    def _annotations(self, path):
        """走訪所有註解節點。

        用 AST 而不是字串比對，有兩個具體理由（開發這一批時兩者都踩到了）：

        1. `Tuple[str | None, str]` 這種**嵌在下標裡**的 PEP 604 union，用 regex 比對
           「註解開頭」抓不到，`compile()` 也會過（語法合法），只有在 3.6 上求值時才
           `TypeError: unsupported operand type(s) for |`。
        2. 反過來，用 `"list["` 當子字串會誤判 —— `mylist[0]` 也含這串。
        """
        import ast

        tree = ast.parse((PROJECT_DIR / path).read_text(encoding="utf-8"))
        for node in ast.walk(tree):
            if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
                args = node.args
                every = list(args.args) + list(args.kwonlyargs)
                every += list(getattr(args, "posonlyargs", []))
                for arg in every:
                    if arg.annotation is not None:
                        yield ast, arg.annotation, "參數 {}".format(arg.arg)
                for extra in (args.vararg, args.kwarg):
                    if extra is not None and extra.annotation is not None:
                        yield ast, extra.annotation, extra.arg
                if node.returns is not None:
                    yield ast, node.returns, "回傳值"
            elif isinstance(node, ast.AnnAssign) and node.annotation is not None:
                yield ast, node.annotation, "變數註解"

    def test_no_post36_constructs(self):
        for path in self._ship_side_files():
            code = self._code_lines(path)
            for token, why, ver in self.FORBIDDEN:
                self.assertNotIn(
                    token, code,
                    "{}：{}（需要 {}，Bionic 船端只有 3.6）".format(path, why, ver),
                )

    def test_no_pep585_builtin_generics_in_annotations(self):
        for path in self._ship_side_files():
            for ast, ann, where in self._annotations(path):
                for sub in ast.walk(ann):
                    if not isinstance(sub, ast.Subscript):
                        continue
                    base = sub.value
                    if isinstance(base, ast.Name) and base.id in self.PEP585_BUILTINS:
                        self.fail(
                            "{}:{} [{}] 用了 PEP 585 的 {}[...]；3.6 求值會 "
                            "TypeError，改用 typing.{}".format(
                                path, sub.lineno, where, base.id,
                                base.id.capitalize()),
                        )

    def test_no_pep604_unions_in_annotations(self):
        for path in self._ship_side_files():
            for ast, ann, where in self._annotations(path):
                for sub in ast.walk(ann):
                    if isinstance(sub, ast.BinOp) and isinstance(sub.op, ast.BitOr):
                        self.fail(
                            "{}:{} [{}] 用了 PEP 604 union（3.10+）；改用 "
                            "typing.Optional / Union".format(path, sub.lineno, where),
                        )

    def test_files_actually_parse(self):
        """順手確認掃描對象真的還在、而且語法沒壞。"""
        for path in self._ship_side_files():
            full = PROJECT_DIR / path
            self.assertTrue(full.is_file(), "{} 不見了".format(path))
            compile(full.read_text(encoding="utf-8"), str(full), "exec")


class WheelhouseClosureTests(unittest.TestCase):
    """離線 wheelhouse 的相依閉包契約：pip 會去找的每一顆，離線包裡都必須有。

    WHA03 IPC-3 首次部署的真實失敗（2026-08-19）：Bionic 的 wheelhouse 帶了 pytest 7.0.1，
    卻沒帶 importlib-metadata —— 那是 pytest 與 pluggy 在 python_version < "3.8" 才宣告的
    **間接**相依。deploy_offline.sh 的「wheelhouse 有才裝」過濾看的是安裝清單上的名字，
    看不見它；wheel_compat.py 檢查的是 tag 與 glibc，也看不見它。於是 --check-only 全綠、
    preflight 全綠，真的跑 pip 才爆，而那時 systemd / sudoers / tmux 都已經改完：

        ERROR: Could not find a version that satisfies the requirement
               importlib-metadata>=0.12; python_version < "3.8" (from pytest)

    這一組把 pip 的相依解析在**開發機**上先做一次：讀每個 wheel 的 METADATA，用該 profile
    的 Python 版本評估 environment marker，一路展開到不動點。

    為什麼版本要明寫而不是用執行中的直譯器：開發機是 3.10，用它評估
    `python_version < "3.8"` 會直接得到「不需要」，整個缺件就看不見了。`pip download
    --python-version 3.6` 也有同樣的坑（它只改 tag 比對，不改 marker），所以那條路也不能
    當成驗證 —— 真正的驗證只有這裡的明寫版本，以及 Bionic 開發機上的實裝。
    """

    # (profile 目錄名, 該平台預裝的 python 完整版本)。版本取自實機：Bionic 3.6.9 /
    # Jammy 3.10.12，與 WheelCompatTests 的 (3, 6) / (3, 10) 是同一組事實。
    PROFILES = (
        ("ubuntu-18.04-arm64", "3.6.9"),
        ("ubuntu-22.04-arm64", "3.10.12"),
    )

    def setUp(self):
        if Requirement is None:
            self.skipTest("環境沒有 packaging（測試堆疊未安裝）")

    # --- 來源：安裝清單讀 deploy_offline.sh，檔案清單讀 MANIFEST ------------
    def _installer_list(self, name):
        """從 deploy_offline.sh 讀出一個 bash 陣列的內容。

        刻意不在測試裡另抄一份清單：抄一份就會有一天與安裝器不一致，而不一致的那一天
        正好就是這道守門該說話的時候。
        """
        source = (DEPLOY_DIR / "deploy_offline.sh").read_text(encoding="utf-8")
        match = re.search(r"^\s*{}=\(([^)]*)\)".format(name), source, re.M)
        self.assertIsNotNone(
            match, "deploy_offline.sh 讀不到 {} 陣列（改名了？）".format(name))
        return [canonicalize_name(item) for item in match.group(1).split()]

    def _manifest_wheels(self, profile):
        """MANIFEST.txt 列出的 wheel 檔名（版控過的事實；*.whl 本身不進 git）。"""
        manifest = DEPLOY_DIR / "platforms" / profile / "wheelhouse" / "MANIFEST.txt"
        names = []
        for line in manifest.read_text(encoding="utf-8").splitlines():
            if line.startswith("#") or not line.strip():
                continue
            names.append(line.split(None, 1)[1].strip())
        return names

    def _index(self, profile):
        """canonical 套件名 -> (Version, 檔名)。同名多版取最新，比照 pip。"""
        index = {}
        for filename in self._manifest_wheels(profile):
            parts = filename.split("-")
            name, version = canonicalize_name(parts[0]), Version(parts[1])
            if name not in index or version > index[name][0]:
                index[name] = (version, filename)
        return index

    def _marker_env(self, python_full_version):
        """PEP 508 的 environment。船上兩個平台都是 aarch64 Linux / CPython。"""
        return {
            "python_version": ".".join(python_full_version.split(".")[:2]),
            "python_full_version": python_full_version,
            "implementation_version": python_full_version,
            "implementation_name": "cpython",
            "platform_python_implementation": "CPython",
            "platform_machine": "aarch64",
            "platform_system": "Linux",
            "sys_platform": "linux",
            "os_name": "posix",
            "extra": "",
        }

    def _requirements(self, wheel_path, environment):
        """一個 wheel 在這個 environment 下真正需要的相依（已濾掉 extra 與不成立的 marker）。"""
        with zipfile.ZipFile(str(wheel_path)) as archive:
            metadata_name = None
            for entry in archive.namelist():
                if re.match(r"[^/]+\.dist-info/METADATA$", entry):
                    metadata_name = entry
                    break
            self.assertIsNotNone(
                metadata_name, "{} 裡沒有 METADATA（檔案壞了？）".format(wheel_path.name))
            raw = archive.read(metadata_name).decode("utf-8", "replace")
        metadata = Parser().parsestr(raw)
        needed = []
        for line in metadata.get_all("Requires-Dist") or []:
            requirement = Requirement(line)
            if requirement.marker is not None \
                    and not requirement.marker.evaluate(environment):
                continue
            needed.append(requirement)
        return metadata.get("Requires-Python"), needed

    def _roots(self, profile, index):
        """deploy_offline.sh 這一輪實際會丟給 pip 的名字（含它自己的過濾規則）。"""
        roots = list(self._installer_list("RUNTIME_PKGS"))
        for name in self._installer_list("BACKPORT_PKGS") + self._installer_list("TEST_PKGS"):
            if name in index:          # 對應 wheelhouse_has：有才裝
                roots.append(name)
        return roots

    def _walk(self, profile, python_full_version):
        """展開閉包。回傳 (用到的 canonical 名集合, 問題描述清單)。"""
        wheelhouse = DEPLOY_DIR / "platforms" / profile / "wheelhouse"
        index = self._index(profile)
        environment = self._marker_env(python_full_version)
        pending = list(self._roots(profile, index))
        used, problems = set(), []
        while pending:
            name = pending.pop(0)
            if name in used:
                continue
            used.add(name)
            if name not in index:
                continue           # 缺件由呼叫端比對 used - index 找出，這裡不重複記
            version, filename = index[name]
            requires_python, needed = self._requirements(wheelhouse / filename, environment)
            if requires_python and not SpecifierSet(requires_python).contains(
                    python_full_version, prereleases=True):
                problems.append(
                    "{}：Requires-Python {} 不接受 {}".format(
                        filename, requires_python, python_full_version))
            for requirement in needed:
                child = canonicalize_name(requirement.name)
                pending.append(child)
                if child in index and not requirement.specifier.contains(
                        str(index[child][0]), prereleases=True):
                    problems.append(
                        "{} 要 {}，但離線包只有 {} {}".format(
                            filename, requirement, child, index[child][0]))
        return used, index, problems

    # --- 契約 ----------------------------------------------------------------
    def test_installer_package_lists_are_readable(self):
        """解析壞掉時清單會變空，而空清單會讓底下每一項都「通過」。"""
        runtime = self._installer_list("RUNTIME_PKGS")
        self.assertIn("paramiko", runtime)
        self.assertIn("pytest", self._installer_list("TEST_PKGS"))
        self.assertEqual(["dataclasses"], self._installer_list("BACKPORT_PKGS"))

    def test_every_profile_wheelhouse_is_dependency_complete(self):
        """每個 profile 的離線包都要能自給自足地完成安裝（--no-index 沒有第二個來源）。"""
        for profile, python_full_version in self.PROFILES:
            wheelhouse = DEPLOY_DIR / "platforms" / profile / "wheelhouse"
            if not any(wheelhouse.glob("*.whl")):
                continue           # 乾淨 clone：*.whl 不納入版控（見 .gitignore）
            used, index, problems = self._walk(profile, python_full_version)
            missing = sorted(name for name in used if name not in index)
            self.assertEqual(
                [], missing,
                "{}（python {}）的 wheelhouse 缺少間接相依：{}。"
                "pip --no-index 會整批安裝失敗（連 paramiko 都不會裝），"
                "請補上輪子並更新 MANIFEST.txt。".format(
                    profile, python_full_version, ", ".join(missing)),
            )
            self.assertEqual([], problems, "\n".join(problems))

    def test_no_wheel_is_dead_weight(self):
        """離線包不該帶閉包用不到的輪子 —— 多半代表清單改了而檔案沒跟著整理。"""
        for profile, python_full_version in self.PROFILES:
            wheelhouse = DEPLOY_DIR / "platforms" / profile / "wheelhouse"
            if not any(wheelhouse.glob("*.whl")):
                continue
            used, index, _problems = self._walk(profile, python_full_version)
            unused = sorted(name for name in index if name not in used)
            self.assertEqual(
                [], unused,
                "{} 的 MANIFEST 列了閉包用不到的輪子：{}".format(profile, ", ".join(unused)),
            )

    def test_bionic_carries_importlib_metadata_for_pytest(self):
        """回歸：pytest 7.0.1 在 3.6 上的 importlib-metadata 必須留在 Bionic 的清單裡。

        對 MANIFEST 斷言而不是對目錄，這樣乾淨 clone 上也守得住（*.whl 不進版控）。
        """
        names = set()
        for filename in self._manifest_wheels("ubuntu-18.04-arm64"):
            names.add(canonicalize_name(filename.split("-")[0]))
        for required in ("importlib-metadata", "zipp"):
            self.assertIn(
                required, names,
                "Bionic 的 wheelhouse 少了 {} —— pytest / pluggy 在 python<3.8 需要它，"
                "少了就會在船上跑 pip 時整批失敗".format(required),
            )


class WheelhouseLayoutTests(unittest.TestCase):
    """per-profile wheelhouse 的佈局契約。"""

    def test_deploy_resolves_wheelhouse_from_profile(self):
        source = (DEPLOY_DIR / "deploy_offline.sh").read_text(encoding="utf-8")
        self.assertIn("resolve_wheelhouse", source)
        self.assertIn('WHEELHOUSE="$prof_wh"', source)
        # manifest 要跟著 wheelhouse 走，不能再指回共用的 deploy/MANIFEST.txt。
        self.assertIn('MANIFEST="${prof_wh}/MANIFEST.txt"', source)

    def test_guard_runs_before_any_mutation(self):
        """相容性檢查必須在階段 A 之前 —— 這是整個守門的意義所在。"""
        source = (DEPLOY_DIR / "deploy_offline.sh").read_text(encoding="utf-8")
        guard = source.index("wheel_compat.py")
        preflight_end = source.index("stage_vessel_info")
        self.assertLess(
            guard, preflight_end,
            "wheel_compat 的呼叫跑到階段 A 之後了；那樣擋不住「部署到一半失去 OTA」"
        )

    def test_every_shipped_profile_wheelhouse_has_a_manifest(self):
        platforms = DEPLOY_DIR / "platforms"
        for profile in sorted(p for p in platforms.iterdir() if p.is_dir()):
            wh = profile / "wheelhouse"
            if not wh.is_dir():
                continue
            if not any(wh.glob("*.whl")):
                continue
            manifest = wh / "MANIFEST.txt"
            self.assertTrue(
                manifest.is_file(),
                "{} 有輪子卻沒有 MANIFEST.txt".format(wh),
            )
            listed = set()
            for line in manifest.read_text(encoding="utf-8").splitlines():
                if line.startswith("#") or not line.strip():
                    continue
                listed.add(line.split(None, 1)[1].strip())
            actual = {p.name for p in wh.glob("*.whl")}
            self.assertEqual(
                listed, actual,
                "{} 的 MANIFEST.txt 與實際檔案不一致".format(wh),
            )

    def test_runtime_and_test_stack_are_installed_by_separate_pip_calls(self):
        """兩組相依必須分兩次 pip 呼叫。

        pip 的相依解析是全有全無的：併成一次時，測試堆疊少一顆**間接**相依就會連
        paramiko 一起不裝 —— WHA03 IPC-3 首次部署就是這個形狀（Bionic 的 wheelhouse 少了
        importlib-metadata）。執行期相依裝不起來必須中止；測試堆疊裝不起來只能警告。
        """
        source = (DEPLOY_DIR / "deploy_offline.sh").read_text(encoding="utf-8")
        self.assertEqual(
            2, source.count("-m pip install \\"),
            "stage_venv 應該有兩次 pip install（執行期相依一次、測試堆疊一次）")
        # 測試堆疊不能再併進 PKGS —— 併進去就等於回到「一次呼叫」。
        self.assertIn('test_pkgs+=("$pkg")', source)
        self.assertNotIn('PKGS+=("$pkg")\n      else\n        skipped', source)

        runtime_fail = source.index('err "pip 安裝失敗')
        test_stack = source.index('"${test_pkgs[@]}"')
        done = source.index('ok "套件安裝完成"')
        self.assertLess(runtime_fail, test_stack, "執行期相依的失敗處理應在測試堆疊之前")
        self.assertIn('exit "$PIP_RC"', source[runtime_fail:test_stack])
        # 測試堆疊那一段只能 warn，不能有任何 exit / err。
        tail = source[test_stack:done]
        self.assertIn("測試堆疊安裝失敗", tail)
        self.assertNotIn("exit ", tail)
        self.assertNotIn("err ", tail)

    def test_failed_runtime_install_removes_the_half_built_venv(self):
        """半成品 venv 比沒有 venv 更危險：OTA 腳本只檢查 bin/python 在不在。

        script/run_sftp_self_update.sh 的守門是 `[[ ! -x "$VENV_PY" ]]`，「venv 在、
        paramiko 不在」會通過它，然後在 OTA 當下才 ImportError —— 那時船已經在海上。
        只收自己這一輪建立的（venv_created），沿用既有 venv 時不能碰。
        """
        source = (DEPLOY_DIR / "deploy_offline.sh").read_text(encoding="utf-8")
        self.assertIn("local venv_created=0", source)
        self.assertIn("venv_created=1", source)
        cleanup = source.index('if [ "$venv_created" -eq 1 ]; then')
        self.assertIn('rm -rf "$VENV_DIR"', source[cleanup:cleanup + 400])
        self.assertLess(
            source.index('err "pip 安裝失敗'), cleanup,
            "清掉半成品 venv 應該發生在 pip 失敗的處理裡")

    def test_test_stack_is_filtered_by_availability(self):
        """測試堆疊要按 wheelhouse 實際有什麼裝什麼。

        Bionic 的 py3.6 沒有任何真的 exceptiongroup（PyPI 上只有 0.0.0a0 佔位套件），
        不該為此讓整個部署失敗 —— 測試堆疊不是船上跑服務的必要條件。
        """
        source = (DEPLOY_DIR / "deploy_offline.sh").read_text(encoding="utf-8")
        self.assertIn("skipped+=", source)
        self.assertIn("RUNTIME_PKGS", source)


if __name__ == "__main__":
    unittest.main()


class UnattendedReconcileTests(unittest.TestCase):
    """`--unattended`（每日補裝）的契約。

    這個模式由 scheduler 的 nssms-deploy-reconcile.timer 每天呼叫一次，跑的是與人工
    部署**同一份** stage 清單。它的價值全部建立在「與人工部署共用知識來源」上，所以
    這一組測試守的不是功能，而是那幾條讓它不會變成第二份清單、也不會每天搞壞船的界線。
    """

    SOURCE = (Path(__file__).resolve().parents[1] / "deploy" / "deploy_offline.sh").read_text(
        encoding="utf-8"
    )

    def _stage_body(self, name):
        """抽出某個 stage 函式的函式體（到下一個 column-0 函式定義為止）。"""
        start = self.SOURCE.index("\n{}() {{".format(name))
        rest = self.SOURCE[start + 1 :]
        end = re.search(r"^[a-z_]+\(\) \{", rest[len(name) + 5 :], re.M)
        return rest[: len(name) + 5 + end.start()] if end else rest

    def test_mutually_exclusive_with_check_only(self):
        """一個要改機器、一個保證不改。同時給是說不清楚要哪個，拒絕比猜好。"""
        proc = run_bash(
            "bash deploy/deploy_offline.sh --unattended --check-only </dev/null"
        )
        self.assertEqual(proc.returncode, 2, proc.stdout)
        self.assertIn("不能同時使用", proc.stdout)

    def test_implies_no_launch(self):
        """絕不碰階段 C。啟動流程會去搶 launcher 的鎖，而那支鎖的等待上限是 2100 秒 ——
        一支 TimeoutStartSec=1800 的 timer 撞上去就是每天一次 systemd 逾時。"""
        self.assertIn("--unattended)  UNATTENDED=1; RUN_LAUNCH=0 ;;", self.SOURCE)

    def test_never_touches_resident_services(self):
        """install_services.sh 是無條件 restart（沒有內容比對），每天呼叫等於每天重啟
        heartbeat / alarm-controller / board-server / button。這是這個模式最貴的一條
        界線 —— 少了它，一次重構就會讓全船隊的告警控制器每天斷一次。"""
        body = self._stage_body("stage_scheduler_units")
        # 只看會**改機器**的那一次;同一個 stage 裡另有一次帶 --check-only 的唯讀探測。
        run_line = [
            ln
            for ln in body.splitlines()
            if ln.strip() == 'run_rc bash "$SERVICES_INSTALLER"'
        ]
        self.assertEqual(len(run_line), 1, "install_services 的變更呼叫點應該只有一處")
        # 用行號比，不用字元位置:同一個 stage 裡先出現的是 --check-only 那次唯讀探測。
        lines = body.splitlines()
        call_at = next(
            i for i, ln in enumerate(lines) if ln.strip() == 'run_rc bash "$SERVICES_INSTALLER"'
        )
        guard_at = next(
            i
            for i, ln in enumerate(lines[:call_at])
            if ln.strip() == 'if [ "$UNATTENDED" -eq 1 ]; then'
        )
        self.assertLess(
            guard_at, call_at, "無人模式的守衛必須排在 install_services 的變更呼叫之前"
        )

    # --- 常駐服務:無人模式只跑 install_services.sh --policy-off(只停不起) -----------------

    #: 假 install_services.sh。帶 marker 的版本認得 --policy-off(deploy_offline.sh 用 grep
    #: '--policy-off)' 判斷),不帶的是舊版 scheduler。
    FAKE_SERVICES = (
        "#!/usr/bin/env bash\n"
        'printf "%s\\n" "ARGS[$*]" >> "$(dirname "$0")/calls"\n'
        "{marker}"
        'echo "[ OK ] --policy-off 完成：本次停用 {stopped} 支、原本就停用 0 支（其他常駐服務沒有碰）"\n'
        "exit {rc}\n"
    )

    def _run_services_stage(self, unattended=1, marker=True, rc=0, stopped=1, installer=True):
        """在 set -euo pipefail 下對暫存的 share/ 跑 stage_scheduler_units。回傳 (stdout, calls)。"""
        tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, tmp)
        sched = os.path.join(tmp, "share", "scheduler")
        os.makedirs(sched)
        with open(os.path.join(sched, "install_timers.sh"), "w") as fh:
            fh.write("exit 0\n")
        if installer:
            with open(os.path.join(sched, "install_services.sh"), "w") as fh:
                fh.write(self.FAKE_SERVICES.format(
                    marker="case x in --policy-off) ;; esac\n" if marker else "",
                    stopped=stopped, rc=rc))
        script = "\n".join((
            "set -euo pipefail",
            'SHARE_DIR="$1"; UNATTENDED={}; CHECK_ONLY=0; DRYRUN_NOTE=""; UNATTENDED_FAIL=0'.format(
                unattended),
            'info(){ echo "[INFO] $*"; }; ok(){ echo "[ OK ] $*"; }',
            'warn(){ echo "[WARN] $*"; }; err(){ echo "[FAIL] $*"; }',
            "sudo_obtainable(){ return 0; }; ask_yn(){ return 0; }; mutating(){ :; }",
            "run_rc() { RC=0; \"$@\" || RC=$?; }",
            'unattended_note_fail(){ [ "$UNATTENDED" -eq 1 ] || return 1; '
            'UNATTENDED_FAIL=$((UNATTENDED_FAIL+1)); return 0; }',
            self._stage_body("stage_scheduler_units"),
            "stage_scheduler_units",
            'echo "RESULT fail=$UNATTENDED_FAIL services=[$SERVICES_STATUS]"',
        ))
        proc = subprocess.run(["bash", "-c", script, "harness", os.path.join(tmp, "share")],
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        out = proc.stdout.decode("utf-8")
        self.assertEqual(proc.returncode, 0, out)
        calls_path = os.path.join(sched, "calls")
        calls = open(calls_path, encoding="utf-8").read().splitlines() if os.path.exists(calls_path) else []
        return out, calls

    def test_unattended_runs_only_policy_off(self):
        """每日補裝對常駐服務**只**呼叫 --policy-off:停用依船策略停用的,其他服務不重啟。"""
        out, calls = self._run_services_stage()
        self.assertEqual(calls, ["ARGS[--policy-off]"], out)
        self.assertIn("RESULT fail=0 services=[只套用依策略停用：本次停用 1 支、原本就停用 0 支"
                      "（其他常駐服務不碰）]", out)

    def test_unattended_policy_off_failure_is_recorded(self):
        """停不下來:記進 UNATTENDED_FAIL(unit 會是 failed,岸端看得到),其餘照跑。"""
        out, calls = self._run_services_stage(rc=1, stopped=0)
        self.assertEqual(calls, ["ARGS[--policy-off]"], out)
        self.assertIn("RESULT fail=1 services=[依策略停用失敗（exit=1）：本次停用 0 支", out)

    def test_unattended_with_old_scheduler_skips_services(self):
        """scheduler 與 sftp_transfer 各自 OTA:舊版 install_services.sh 不認得 --policy-off
        (會 exit 2),所以不呼叫它 —— 照舊略過,也不算失敗。"""
        out, calls = self._run_services_stage(marker=False)
        self.assertEqual(calls, [], out)
        self.assertIn("RESULT fail=0 services=[略過（scheduler 太舊，不支援 --policy-off；開機時處理）]", out)

    def test_unattended_without_installer(self):
        out, calls = self._run_services_stage(installer=False)
        self.assertIn("RESULT fail=0 services=[略過（找不到安裝腳本）]", out)

    def test_interactive_deploy_still_runs_full_install(self):
        """人工部署照舊跑完整安裝(enable + restart),不是 --policy-off。"""
        out, calls = self._run_services_stage(unattended=0)
        self.assertEqual(calls, ["ARGS[]"], out)

    def test_unattended_branch_never_calls_installer_without_policy_off(self):
        """靜態:無人模式那一段裡,每一次呼叫 install_services.sh 都帶 --policy-off。
        行為測試只走得到目前的分支;這一條擋的是日後在那一段多加一個呼叫點。"""
        body = self._stage_body("stage_scheduler_units")
        start = body.index('    if [ "$UNATTENDED" -eq 1 ]; then')
        end = body.index('    elif [ ! -f "$SERVICES_INSTALLER" ]; then', start)
        branch = body[start:end]
        calls = [ln for ln in branch.splitlines()
                 if re.search(r'(bash|run_rc)[^#]*"\$SERVICES_INSTALLER"', ln)]
        self.assertTrue(calls, "無人模式那一段找不到 --policy-off 的呼叫")
        for ln in calls:
            self.assertIn("--policy-off", ln)

    def test_single_item_failure_does_not_abort_the_round(self):
        """tmux 裝不起來不該讓 sudoers、群組、polkit 這些無關的項目一起停擺。
        stage_tmux 裡每一個 exit 都必須先問過 unattended_note_fail。"""
        body = self._stage_body("stage_tmux")
        lines = body.splitlines()
        for idx, line in enumerate(lines):
            if not re.match(r"\s*exit ", line):
                continue
            window = "\n".join(lines[max(0, idx - 6) : idx])
            if "ask_yn" in window:
                # 「使用者選 n」那一條:它在無人模式下走不到（沒有 tty 就不會進 ask_yn
                # 分支，而是走上面那條 info 後 fall-through）。加守衛只會是死碼。
                continue
            self.assertIn(
                "unattended_note_fail",
                window,
                "stage_tmux 的 `{}` 之前沒有無人模式的降級".format(line.strip()),
            )

    def test_does_not_ask_for_vessel_info(self):
        """身分檔是所有角色判定的根。無人模式下沒有它就該中止，而不是走互動問答
        （那會撞上 create_vessel_info 的 exit 1，訊息還會誤導成「非互動終端機」）。"""
        body = self._stage_body("stage_vessel_info")
        self.assertLess(
            body.index('elif [ "$UNATTENDED" -eq 1 ]; then'),
            body.index("create_vessel_info"),
            "無人模式的分支必須排在 create_vessel_info 之前",
        )

    def test_writes_no_transcript(self):
        """每天一份 deploy_offline_*.log 而 cleanup_rules.json 裡沒有規則涵蓋它，
        一年就是 365 個孤兒檔 —— 而那個目錄也不會被收上岸。記錄改由 unit_log.sh 負責。"""
        body = self._stage_body("start_transcript")
        self.assertLess(
            body.index('if [ "$UNATTENDED" -eq 1 ]; then'),
            body.index('local dir="${SCRIPT_DIR}/logs"'),
            "無人模式必須在算出記錄路徑之前就 return",
        )

    def test_gate_uses_sudo_obtainable_not_tty(self):
        """那 8 道閘門真正的條件是「能不能不靠人取得 sudo」，不是「有沒有 tty」。
        這條守的是**日後新增 stage 的人**：手寫 `[ ! -t 0 ]` 會讓新項目永遠補不到船上。"""
        stages = (
            "stage_autostart",
            "stage_clink_migration",
            "stage_docker_group",
            "stage_unattended_boot",
            "stage_scheduler_units",
            "stage_apt_repair",
            "stage_teamviewer",
        )
        for name in stages:
            body = self._stage_body(name)
            self.assertIn("sudo_obtainable", body, "{} 沒有用 sudo_obtainable".format(name))
            self.assertNotIn(
                "[ ! -t 0 ]", body, "{} 仍在用 tty 當閘門".format(name)
            )

    def test_blocked_is_not_the_same_as_failed(self):
        """「做了但失敗」要修安裝器，「想做但沒授權」要修密碼檔 —— 兩種修法完全不同。
        折成同一個離開碼等於把唯一能讓岸上動手的線索丟掉。"""
        self.assertIn('[ "$UNATTENDED_FAIL" -eq 0 ] || exit 1', self.SOURCE)
        self.assertIn('[ "$UNATTENDED_BLOCKED" -eq 0 ] || exit 3', self.SOURCE)

    def test_teamviewer_update_never_aborts_the_round(self):
        """TeamViewer 更新不是部署的必要條件:裝不起來不能讓後面的項目(或人工部署)停擺。
        所以這一步沒有任何 exit,失敗一律走 unattended_note_fail。"""
        body = self._stage_body("stage_teamviewer")
        self.assertIsNone(re.search(r"^\s*exit\b", body, re.M), "stage_teamviewer 裡不該有 exit")
        self.assertIn('unattended_note_fail "TeamViewer 更新失敗', body)

    def test_teamviewer_update_judges_before_it_installs(self):
        """要不要裝由 install_teamviewer.sh --status 判斷(依船策略、版本、deb、模擬安裝),
        這裡不重寫一份。--check-only 與拿不到 sudo 都要在變更呼叫之前就 return。"""
        body = self._stage_body("stage_teamviewer")
        lines = [ln.strip() for ln in body.splitlines()]
        status_at = lines.index('run_rc bash "$installer" --status')
        install_at = lines.index('run_rc bash "$installer"')
        self.assertLess(status_at, install_at)
        before = "\n".join(lines[status_at:install_at])
        for guard in ('if [ "$CHECK_ONLY" -eq 1 ]; then', "if ! sudo_obtainable; then",
                      'mutating "以 apt-get 離線更新 TeamViewer"', "5) ;;"):
            self.assertIn(guard, before, "安裝之前少了:{}".format(guard))

    def test_teamviewer_update_runs_after_tmux_and_is_in_both_summaries(self):
        """A8b:在階段 A(還允許輸入的那一段)裡;兩份總結都有它那一欄。"""
        self.assertLess(self.SOURCE.index("  stage_tmux  "),
                        self.SOURCE.index("  stage_teamviewer  "))
        self.assertLess(self.SOURCE.index("  stage_teamviewer  "),
                        self.SOURCE.index("  stage_launch_decision  "))
        for summary in ("stage_summary", "stage_summary_unattended"):
            self.assertIn("TeamViewer 更新", self._stage_body(summary), summary)
        self.assertIn('TEAMVIEWER_STATUS="未執行"\n', self.SOURCE.split("stage_teamviewer() {")[0],
                      "set -u 下兩份總結都會讀它:要在 file scope 先給值")

    # --- apt 依賴修復(A8a)----------------------------------------------------

    def test_apt_repair_never_aborts_the_round(self):
        """修不好不能讓後面的項目停擺:沒有 exit,失敗一律走 unattended_note_fail。"""
        body = self._stage_body("stage_apt_repair")
        self.assertIsNone(re.search(r"^\s*exit\b", body, re.M), "stage_apt_repair 裡不該有 exit")
        self.assertIn('unattended_note_fail "apt 依賴修復失敗', body)

    def test_apt_repair_judges_before_it_installs(self):
        """要不要修由 install_apt_repair.sh --status 判斷,這裡不重寫一份。
        --check-only 與拿不到 sudo 都要在變更呼叫之前就 return。"""
        body = self._stage_body("stage_apt_repair")
        lines = [ln.strip() for ln in body.splitlines()]
        status_at = lines.index('run_rc bash "$installer" --status')
        install_at = lines.index('run_rc bash "$installer"')
        self.assertLess(status_at, install_at)
        before = "\n".join(lines[status_at:install_at])
        for guard in ('if [ "$CHECK_ONLY" -eq 1 ]; then', "if ! sudo_obtainable; then",
                      'mutating "以 apt-get 離線補回斷掉的 apt 依賴"', "5) ;;"):
            self.assertIn(guard, before, "安裝之前少了:{}".format(guard))
        self.assertNotIn("apt-get", "\n".join(ln for ln in lines if not ln.startswith(("#", "mutating", "info"))),
                         "apt-get 的參數只能由 scheduler 的 install_apt_repair.sh 決定(不加 -f、--no-remove)")

    def test_apt_repair_runs_before_teamviewer_and_is_in_both_summaries(self):
        """A8a:**必須在 TeamViewer 之前** —— apt 依賴斷掉時 TeamViewer 的模擬一定失敗;
        同一輪先修好,TeamViewer 才裝得上(否則要多等一天)。兩份總結都有它那一欄。"""
        self.assertLess(self.SOURCE.index("  stage_tmux  "),
                        self.SOURCE.index("  stage_apt_repair  "))
        self.assertLess(self.SOURCE.index("  stage_apt_repair  "),
                        self.SOURCE.index("  stage_teamviewer  "))
        for summary in ("stage_summary", "stage_summary_unattended"):
            self.assertIn("apt 依賴修復", self._stage_body(summary), summary)
        self.assertIn('APT_REPAIR_STATUS="未執行"\n', self.SOURCE.split("stage_apt_repair() {")[0],
                      "set -u 下兩份總結都會讀它:要在 file scope 先給值")

    # --- 停用 GNOME tracker(A8c)----------------------------------------------

    def test_gnome_tracker_never_aborts_the_round(self):
        """停用 tracker 不是部署的必要條件:失敗不能讓後面的項目停擺。沒有 exit,失敗走 unattended_note_fail。"""
        body = self._stage_body("stage_gnome_tracker")
        self.assertIsNone(re.search(r"^\s*exit\b", body, re.M), "stage_gnome_tracker 裡不該有 exit")
        self.assertIn('unattended_note_fail "GNOME tracker 套用失敗', body)

    def test_gnome_tracker_judges_before_it_changes_and_needs_no_sudo(self):
        """要不要停由 install_gnome_tracker_off.sh --status 判斷(依船策略、這台有沒有 tracker、
        哪些是那支腳本停的),這裡不重寫一份。全是 systemctl --user:不該有 sudo 閘門 ——
        加了的話,沒有密碼檔的船(多數)會永遠補不到。"""
        body = self._stage_body("stage_gnome_tracker")
        lines = [ln.strip() for ln in body.splitlines()]
        status_at = lines.index('run_rc bash "$installer" --status')
        apply_at = lines.index('run_rc bash "$installer"')
        self.assertLess(status_at, apply_at)
        before = "\n".join(lines[status_at:apply_at])
        for guard in ('if [ "$CHECK_ONLY" -eq 1 ]; then', "5) ;;", "7) TRACKER_STATUS="):
            self.assertIn(guard, before, "套用之前少了:{}".format(guard))
        self.assertNotIn("sudo_obtainable", body)
        self.assertIsNone(re.search(r"^\s*(run_rc\s+)?sudo\b", body, re.M), "不該呼叫 sudo")

    def test_gnome_tracker_runs_after_teamviewer_and_is_in_both_summaries(self):
        """A8c:在階段 A 裡、TeamViewer 之後;兩份總結都有它那一欄。"""
        self.assertLess(self.SOURCE.index("  stage_teamviewer  "),
                        self.SOURCE.index("  stage_gnome_tracker  "))
        self.assertLess(self.SOURCE.index("  stage_gnome_tracker  "),
                        self.SOURCE.index("  stage_launch_decision  "))
        for summary in ("stage_summary", "stage_summary_unattended"):
            self.assertIn("GNOME tracker", self._stage_body(summary), summary)
        self.assertIn('TRACKER_STATUS="未執行"\n', self.SOURCE.split("stage_gnome_tracker() {")[0],
                      "set -u 下兩份總結都會讀它:要在 file scope 先給值")

    # --- 18.04 IPC-3 的舊系統殘留(A8e)----------------------------------------

    def _run_legacy_stage(self, status_rc, run_rc, unattended=1, present=True):
        """在假的 share/ 底下實跑 stage;假的清理腳本把每次呼叫記下來。"""
        with tempfile.TemporaryDirectory() as tmp:
            sched = Path(tmp) / "scheduler"
            sched.mkdir()
            if present:
                (sched / "cleanup_legacy_ipc3.sh").write_text(
                    'echo "call:${1:-run}" >> "%s/calls"\n'
                    '[ "${1:-}" = --status ] && exit %d\nexit %d\n' % (tmp, status_rc, run_rc))
            script = "\n".join([
                "set -euo pipefail", 'SHARE_DIR="%s"' % tmp, "CHECK_ONLY=0; UNATTENDED=%d" % unattended,
                "info(){ :; }; ok(){ :; }; err(){ :; }; mutating(){ :; }; FAILS=0",
                "unattended_note_fail(){ FAILS=$((FAILS+1)); }",
                'run_rc() { RC=0; "$@" || RC=$?; }',
                self._stage_body("stage_legacy_ipc3"),
                "stage_legacy_ipc3", 'echo "S=$LEGACY_IPC3_STATUS F=$FAILS"'])
            proc = subprocess.run(["bash", "-c", script], stdout=subprocess.PIPE,
                                  stderr=subprocess.STDOUT, universal_newlines=True)
            self.assertEqual(proc.returncode, 0, proc.stdout)
            calls = Path(tmp) / "calls"
            return proc.stdout, calls.read_text().split() if calls.exists() else []

    def test_legacy_ipc3_stage_maps_exit_codes(self):
        both = ["call:--status", "call:run"]
        for status_rc, rc, text, fails, calls in (
                (5, 0, "本次清除完成", 0, both), (5, 8, "明天再試", 0, both),
                (5, 1, "清除失敗", 1, both), (0, 0, "已清完", 0, both[:1]),
                (6, 0, "不適用", 0, both[:1]), (1, 0, "無法判斷", 1, both[:1])):
            with self.subTest(status_rc=status_rc, rc=rc):
                out, got = self._run_legacy_stage(status_rc, rc)
                self.assertIn(text, out)
                self.assertIn("F=%d" % fails, out)
                self.assertEqual(got, calls)

    def test_legacy_ipc3_only_deletes_when_unattended(self):
        out, calls = self._run_legacy_stage(5, 0, unattended=0)
        self.assertIn("待清除", out)
        self.assertEqual(calls, ["call:--status"])
        self.assertIn("略過", self._run_legacy_stage(5, 0, present=False)[0])

    def test_legacy_ipc3_is_wired_and_in_both_summaries(self):
        self.assertLess(self.SOURCE.index("  stage_legacy_ipc3  "),
                        self.SOURCE.index("  stage_launch_decision  "))
        for summary in ("stage_summary", "stage_summary_unattended"):
            self.assertIn("LEGACY_IPC3_STATUS", self._stage_body(summary), summary)
        self.assertIn('LEGACY_IPC3_STATUS="未執行"\n', self.SOURCE.split("stage_legacy_ipc3() {")[0])

    # --- IPC-3 一次性舷梯截圖 --------------------------------------------------

    def test_gangway_snapshot_stage_maps_exit_codes(self):
        for rc, text, fails in ((0, "已完成", 0), (6, "不適用", 0), (7, "不再試", 0),
                                (1, "失敗", 1), (None, "略過", 0)):
            with self.subTest(rc=rc), tempfile.TemporaryDirectory() as tmp:
                sched = Path(tmp) / "scheduler"
                sched.mkdir()
                if rc is not None:
                    (sched / "gangway_snapshot_once.sh").write_text("exit %d\n" % rc)
                script = "\n".join([
                    "set -euo pipefail", 'SHARE_DIR="%s"; FAILS=0' % tmp, "info(){ :; }",
                    "unattended_note_fail(){ FAILS=$((FAILS+1)); }",
                    'run_rc() { RC=0; "$@" || RC=$?; }',
                    self._stage_body("stage_gangway_snapshot"),
                    "stage_gangway_snapshot", 'echo "S=$GANGWAY_STATUS F=$FAILS"'])
                proc = subprocess.run(["bash", "-c", script], stdout=subprocess.PIPE,
                                      stderr=subprocess.STDOUT, universal_newlines=True)
                self.assertEqual(proc.returncode, 0, proc.stdout)
                self.assertIn(text, proc.stdout)
                self.assertIn("F=%d" % fails, proc.stdout)

    def test_gangway_snapshot_runs_last_and_only_unattended(self):
        self.assertIn('  if [ "$UNATTENDED" -eq 1 ]; then\n    stage_gangway_snapshot ', self.SOURCE)
        self.assertEqual(self.SOURCE.count("\n    stage_gangway_snapshot "), 1)
        self.assertLess(self.SOURCE.index("  stage_automation_check\n"),
                        self.SOURCE.index("    stage_gangway_snapshot "))
        self.assertIn("GANGWAY_STATUS", self._stage_body("stage_summary_unattended"))

    # --- booster 完整性 / 版本(A1b)-------------------------------------------

    def test_booster_integrity_never_aborts_the_round(self):
        """比照 TeamViewer:擋下部署修不好壞檔。損毀一律走 unattended_note_fail。"""
        body = self._stage_body("stage_booster_integrity")
        self.assertIsNone(re.search(r"^\s*exit\b", body, re.M), "stage_booster_integrity 裡不該有 exit")
        self.assertIn('unattended_note_fail "booster 有損毀的檔', body)
        self.assertIn('unattended_note_fail "booster 完整性檢查器沒有交出結論', body)

    def test_booster_integrity_trusts_the_verdict_line_not_the_exit_code(self):
        """空的 .py 執行起來 rc=0 —— 檢查器自己被截斷時,只看離開碼會得到「OK」。"""
        body = self._stage_body("stage_booster_integrity")
        self.assertIn("grep -E '^BOOSTER_INTEGRITY status='", body)
        verdict_check = body.index('if [ -z "$verdict" ]; then')
        self.assertLess(verdict_check, body.index('case "$RC" in'),
                        "沒有結論行的判斷必須排在解讀離開碼之前")

    def test_booster_integrity_runs_early_and_is_read_only(self):
        """要在 scheduler 的安裝器動系統之前跑;它需要 DEPLOY_VSL_UPPER 判斷 CLINK。"""
        main = self._stage_body("main")
        self.assertLess(main.index("  compute_identity  "), main.index("  stage_booster_integrity  "))
        self.assertLess(main.index("  stage_booster_integrity  "),
                        main.index("  stage_scheduler_units  "))
        body = self._stage_body("stage_booster_integrity")
        self.assertNotIn("mutating", body)
        self.assertIn("--dev", body)
        # VENV_PY 到階段 B 才賦值;這裡讀它在 set -u 下會直接中止部署。
        self.assertNotIn("$VENV_PY", body)

    def test_booster_versions_are_logged_before_any_preflight_exit(self):
        """版本要在 preflight 任何 exit 之前印出:preflight 失敗與 --check-only 的記錄最需要它。"""
        body = self._stage_body("banner_and_preflight")
        self.assertIn("log_booster_versions", body)
        first_exit = re.search(r"^[^#\n]*\bexit\b", body, re.M)   # 只看程式碼,不看註解
        self.assertIsNotNone(first_exit)
        self.assertLess(body.index("\n  log_booster_versions\n"), first_exit.start())
        for summary in ("stage_summary", "stage_summary_unattended"):
            self.assertIn("booster 版本", self._stage_body(summary), summary)
            self.assertIn("booster 完整性", self._stage_body(summary), summary)
        head = self.SOURCE.split("booster_version_of() {")[0]
        self.assertIn('BOOSTER_VERSIONS="未讀取"\n', head)
        self.assertIn('BOOSTER_INTEGRITY_STATUS="未執行"\n', head)

    def _run_booster_stage(self, mutate=None, unattended=1, vessel="WH102", check_only=0):
        """抽出三個函式,在 set -euo pipefail 下對暫存的 share/ 跑一次。回傳 stdout。"""
        funcs = "\n".join(self._stage_body(n) for n in (
            "booster_version_of", "log_booster_versions", "stage_booster_integrity"))
        tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, tmp)
        share = os.path.join(tmp, "share")
        for name, files in (
            ("sftp_transfer", {"main.py": b"import sys\nsys.exit(0)\n", "run.sh": b"echo ok\n"}),
            ("scheduler", {"reboot_launcher.sh": b"echo boot\n", "pkg/__init__.py": b""}),
        ):
            root = os.path.join(share, name)
            for rel, data in files.items():
                os.makedirs(os.path.dirname(os.path.join(root, rel)), exist_ok=True)
                with open(os.path.join(root, rel), "wb") as fh:
                    fh.write(data)
            with open(os.path.join(root, "VERSION.json"), "w") as fh:
                json.dump({"version": "1.0.0"}, fh)
            with open(os.path.join(root, "VERSION.stamp.json"), "w") as fh:
                json.dump({"version": "1.0.0", "commit": "abc1234",
                           "build_time": "2026-11-04T00:00:00+00:00",
                           "files": {rel: hashlib.sha256(d).hexdigest() for rel, d in files.items()}},
                          fh)
        os.makedirs(os.path.join(share, "sftp_transfer", "deploy"))
        os.makedirs(os.path.join(share, ".env"))
        shutil.copy(str(PROJECT_DIR / "deploy" / "booster_integrity.py"),
                    os.path.join(share, "sftp_transfer", "deploy"))
        if mutate:
            mutate(share)
        script = "\n".join((
            "set -euo pipefail",
            'SHARE_DIR="$1"; PROJECT_DIR="$SHARE_DIR/sftp_transfer"; SCRIPT_DIR="$PROJECT_DIR/deploy"',
            'UNATTENDED={}; DEPLOY_VSL_UPPER={}; PYTHON_BIN="{}"; VENV_DIR=/nonexistent; CHECK_ONLY={}'.format(
                unattended, vessel, sys.executable, check_only),
            'UNATTENDED_FAIL=0; BOOSTER_VERSIONS="未讀取"; BOOSTER_INTEGRITY_STATUS="未執行"',
            'info(){ echo "[INFO] $*"; }; ok(){ echo "[ OK ] $*"; }',
            'warn(){ echo "[WARN] $*"; }; err(){ echo "[FAIL] $*"; }',
            'unattended_note_fail(){ [ "$UNATTENDED" -eq 1 ] || return 1; '
            'UNATTENDED_FAIL=$((UNATTENDED_FAIL+1)); return 0; }',
            funcs,
            "log_booster_versions",
            "stage_booster_integrity",
            'echo "RESULT fail=$UNATTENDED_FAIL versions=[$BOOSTER_VERSIONS] status=[$BOOSTER_INTEGRITY_STATUS]"',
        ))
        self.last_share = share
        proc = subprocess.run(["bash", "-c", script, "harness", share],
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        out = proc.stdout.decode("utf-8")
        self.assertEqual(proc.returncode, 0, out)
        return out

    def test_booster_stage_clean_tree(self):
        out = self._run_booster_stage()
        self.assertIn("RESULT fail=0 versions=[sftp_transfer 1.0.0、scheduler 1.0.0] status=[OK]", out)
        self.assertIn("stamp 1.0.0 @ abc1234", out)

    def test_booster_stage_remembers_mismatches_except_on_clink(self):
        """持續不一致要靠狀態檔;它放 share/.env/(不在 OTA 範圍內)。CLINK 帶 --dev,不計持續。"""
        def drift(share):
            with open(os.path.join(share, "sftp_transfer", "run.sh"), "w") as fh:
                fh.write("echo newer\n")
        self._run_booster_stage(drift)
        body = self._stage_body("stage_booster_integrity")
        self.assertIn('args+=(--state "$SHARE_DIR/.env/booster_integrity_state.json")', body)
        self.assertLess(body.index('args+=(--dev)'), body.index('args+=(--state'))

    def test_booster_stage_flags_zero_byte_main_py(self):
        def truncate(share):
            open(os.path.join(share, "sftp_transfer", "main.py"), "wb").close()
        out = self._run_booster_stage(truncate)
        self.assertIn("[CORRUPT] main.py", out)
        self.assertIn("RESULT fail=1", out)
        self.assertIn("損毀 1 個、持續不一致 0 個", out)

    def _sftp_manifest(self):
        path = os.path.join(self.last_share, "sftp_transfer", ".sftp_download_manifest.json")
        if not os.path.exists(path):
            return None
        with open(path, encoding="utf-8") as fh:
            return json.load(fh)

    def test_booster_stage_schedules_redownload_of_corrupt_files(self):
        """修復:壞檔在下載 manifest 標成失效,下一輪 warm 整份重抓(不刪檔、不改名)。"""
        def truncate(share):
            open(os.path.join(share, "sftp_transfer", "main.py"), "wb").close()
        out = self._run_booster_stage(truncate)
        self.assertIn("[REPAIR] main.py", out)
        self.assertIn("已排程 1 個檔在下一輪 warm 重抓", out)
        self.assertEqual(self._sftp_manifest(), {"main.py": {"size": -1, "mtime": -1}})
        self.assertTrue(os.path.exists(os.path.join(self.last_share, "sftp_transfer", "main.py")),
                        "修復不能刪檔")
        self.assertNotIn("下一輪 OTA **不一定**修得好", out, "已排程重抓時不該再說修不好")

    def test_booster_stage_check_only_and_clink_never_repair(self):
        def truncate(share):
            open(os.path.join(share, "sftp_transfer", "main.py"), "wb").close()
        for kwargs in (dict(check_only=1, unattended=0), dict(vessel="CLINK")):
            out = self._run_booster_stage(truncate, **kwargs)
            self.assertNotIn("[REPAIR]", out, kwargs)
            self.assertIsNone(self._sftp_manifest(), "{}:不該寫下載 manifest".format(kwargs))

    def test_booster_stage_flags_a_truncated_checker(self):
        def truncate(share):
            open(os.path.join(share, "sftp_transfer", "deploy", "booster_integrity.py"), "wb").close()
        out = self._run_booster_stage(truncate)
        self.assertIn("RESULT fail=1", out)
        self.assertIn("檢查器本身損毀", out)

    def test_booster_stage_interactive_failure_does_not_count_as_unattended(self):
        def truncate(share):
            open(os.path.join(share, "scheduler", "reboot_launcher.sh"), "wb").close()
        out = self._run_booster_stage(truncate, unattended=0)
        self.assertIn("RESULT fail=0", out)
        self.assertIn("--force-redownload", out)

    def test_booster_stage_warns_on_version_skew(self):
        def bump(share):
            with open(os.path.join(share, "scheduler", "VERSION.json"), "w") as fh:
                json.dump({"version": "2.0.0"}, fh)
        out = self._run_booster_stage(bump)
        self.assertIn("與 stamp(1.0.0)版號不同", out)
        self.assertIn("RESULT fail=0 versions=[sftp_transfer 1.0.0、scheduler 2.0.0]", out)
