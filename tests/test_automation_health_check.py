# -*- coding: utf-8 -*-
"""deploy/automation_health_check.py 的 timer 判定測試。

不碰 systemd:把 systemctl_show() 換成回傳合成屬性的假函式,所以結果不隨「執行測試那台
機器現在裝了哪些 unit」而變(那個狀態會在部署後改變,測試跟著飄就等於沒有測試)。

【這一組守的是什麼】wave 兩支是 README 明載的空樁,而 scheduler 的 install_timers.sh 對
OPTIONAL_UNITS 刻意是「佈署 unit 檔但不 enable」—— 早期它們被 enable 起來、每 10 分鐘觸發
一次 status=127,把 failed 清單佔住並持續污染各 unit 的檔案 log。

所以 `UnitFileState=disabled` 是那兩支的**預期穩定狀態**。timer 這一層原本無條件用 FAIL
(optional 只套用在 evaluate_service 與 ExecStart 檢查上),於是每一條船都固定吐兩個紅字 →
整體 UNHEALTHY,而 deploy_offline.sh 把這支程式當作首次部署唯一的驗證關卡:真正的故障會被
那兩個常駐紅字遮蔽。
"""
import os
import subprocess
import sys
from pathlib import Path
# typing.Dict 而不是 PEP 585 的 dict[...]：這支測試會在船上跑（health_check 會執行整個
# 測試套件），而 Bionic 的 venv 是 3.6 —— dict[str, str] 在 def 求值時就 TypeError，
# 那會讓**整份**測試套件收集失敗（1 error），健康檢查因此永遠是紅的。
from typing import Dict

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "deploy"))

import automation_health_check as hc  # noqa: E402


# 需要 scheduler/timers/*.service 才問得出答案的測試用這個標記。角色限制(ExecCondition
# 允許哪些 base IPC)只寫在 scheduler 出貨的 unit 檔裡,scheduler 不在場時 unit_na_reason
# 一律回答「適用」,判成 FAIL 的是缺件而不是被測邏輯 —— 與 test_timers_list_covers_every
# _scheduler_timer 同一個理由:三個專案各自獨立下載,別人沒下載好不該讓這裡變紅。
requires_scheduler_units = pytest.mark.skipif(
    not hc.TIMERS_DIR.is_dir(), reason="scheduler 不在場:{}".format(hc.TIMERS_DIR)
)


# 一支健康的 timer 該有的屬性。
HEALTHY_TIMER = {
    "LoadState": "loaded",
    "UnitFileState": "enabled",
    "ActiveState": "active",
    "SubState": "waiting",
    "Result": "success",
    "NextElapseUSecRealtime": "Fri 2026-08-14 02:30:00 GMT",
    "LastTriggerUSec": "Thu 2026-08-13 02:30:00 GMT",
}
# install_timers.sh 對「腳本未提供的 optional unit」刻意留下的狀態:佈署了但沒 enable。
DEPLOYED_NOT_ENABLED = {
    "LoadState": "loaded",
    "UnitFileState": "disabled",
    "ActiveState": "inactive",
    "SubState": "dead",
    "Result": "success",
    "NextElapseUSecRealtime": "",
    "LastTriggerUSec": "",
}
# 安裝器對本機 N/A 的 unit 留下的狀態:根本沒裝。
ABSENT_UNIT = {
    "LoadState": "not-found",
    "UnitFileState": "",
    "ActiveState": "inactive",
    "SubState": "dead",
    "Result": "success",
}
# 一支真的壞掉的 timer(enable 了卻沒在跑)。
BROKEN_TIMER = {
    "LoadState": "loaded",
    "UnitFileState": "enabled",
    "ActiveState": "failed",
    "SubState": "failed",
    "Result": "exit-code",
    "NextElapseUSecRealtime": "",
    "LastTriggerUSec": "Thu 2026-08-13 02:30:00 GMT",
}
HEALTHY_ONESHOT = {
    "LoadState": "loaded",
    "UnitFileState": "static",
    "ActiveState": "inactive",
    "SubState": "dead",
    "Result": "success",
    "ExecMainStatus": "0",
}


@pytest.fixture
def fake_systemd(monkeypatch, tmp_path):
    """把 systemctl_show 換掉,並清空 RESULTS。回傳一個「設定每支 unit 屬性」的 dict。

    預設所有 timer 健康、所有 service 正常結束;測試只覆寫它關心的那幾支。
    N/A 的 unit 不在此列 —— 「適用與否」要看 check_timers 收到的 role/vessel,這裡不知道,
    需要整節不出 FAIL 的測試要自己呼叫 mark_na_units_absent()。
    """
    states = {}  # type: Dict[str, Dict[str, str]]

    def fake_show(unit, *properties):
        if unit in states:
            return dict(states[unit], _returncode="0")
        base = HEALTHY_TIMER if unit.endswith(".timer") else HEALTHY_ONESHOT
        return dict(base, _returncode="0")

    monkeypatch.setattr(hc, "systemctl_show", fake_show)
    # N/A 的 unit 會另外看 USER_UNIT_DIR 底下有沒有檔案,那是**真實機器**的狀態:岸端 IPC1
    # 裝著兩支 retention、IPC3 裝著 warning-sign-upload,測試在那裡跑就會被它們染紅。
    # 預設指到一個空目錄;要測「殘留 unit」的測試自己再覆寫。
    monkeypatch.setattr(hc, "USER_UNIT_DIR", tmp_path / "no-user-units")
    # record() 會 print,測試不需要那些輸出;RESULTS 是斷言的來源。
    monkeypatch.setattr(hc, "_COMPACT", True)
    hc.RESULTS.clear()
    return states


def mark_na_units_absent(states, role, vessel=""):
    """把 (role, vessel) 判 N/A 的 unit 設成未安裝 —— 安裝器在那台機器上會留下的狀態。

    少了這一步,夾具會替 N/A unit 回「enabled + active」,check_timers 正確地把它們報成
    「N/A 卻仍啟用」的 FAIL。scheduler 不在場時 unit_na_reason 一律回 None,這裡什麼都
    不做 —— 所以那個錯只在 scheduler 在場(開發機、船上)時才現形,CI 永遠是綠的。
    已經指定過的 unit 不覆寫。
    """
    for stem in hc.TIMERS:
        if hc.unit_na_reason(f"{stem}.service", role, vessel) is not None:
            states.setdefault(f"{stem}.timer", ABSENT_UNIT)
            states.setdefault(f"{stem}.service", ABSENT_UNIT)


def timer_checks():
    """只取 section == "timers" 的結果 → {unit: status}。"""
    return {c.name: c.status for c in hc.RESULTS if c.section == "timers"}


def test_healthy_timer_passes(fake_systemd):
    hc.check_timers(strict_wave=False)
    assert timer_checks()["nssms-warm-env.timer"] == "PASS"


def test_wave_deployed_but_not_enabled_is_skip_not_fail(fake_systemd):
    """**這是回歸測試的核心。**

    install_timers.sh 刻意不 enable 腳本未提供的 wave 空樁,所以 disabled 不是故障。
    這一項若變回 FAIL,全船隊的巡檢會固定 UNHEALTHY,把真正的故障蓋掉。
    """
    fake_systemd["nssms-wave-send.timer"] = DEPLOYED_NOT_ENABLED
    fake_systemd["nssms-wave-update.timer"] = DEPLOYED_NOT_ENABLED
    # 其餘 unit 是一台裝好的 ipc2 該有的樣子:N/A 的沒裝(見 mark_na_units_absent)。
    mark_na_units_absent(fake_systemd, role="ipc2")

    hc.check_timers(strict_wave=False, role="ipc2")
    checks = timer_checks()

    assert checks["nssms-wave-send.timer"] == "SKIP"
    assert checks["nssms-wave-update.timer"] == "SKIP"
    # 降級不得外溢到別的 timer。
    assert checks["nssms-cleanup-old-files.timer"] == "PASS"
    assert checks["nssms-warm-env.timer"] == "PASS"
    # 整體不得因為 wave 而變成有 FAIL。
    fails = [c for c in hc.RESULTS if c.status == "FAIL"]
    if not hc.TIMERS_DIR.is_dir():
        # scheduler 不在場(乾淨 clone / CI)時,targets 這一節會因為找不到 unit 母體
        # 而整片 FAIL —— 那是缺件,不是 wave 降級失效,不該讓這支核心回歸測試變紅。
        fails = [c for c in fails if c.section != "targets"]
    assert not fails


def test_skip_detail_explains_why(fake_systemd):
    """報告上的 SKIP 必須說明原因,否則看起來像「這項沒被檢查」。"""
    fake_systemd["nssms-wave-send.timer"] = DEPLOYED_NOT_ENABLED
    hc.check_timers(strict_wave=False)
    detail = next(
        c.detail for c in hc.RESULTS
        if c.section == "timers" and c.name == "nssms-wave-send.timer"
    )
    assert "install_timers" in detail
    assert "--strict-wave" in detail


def test_strict_wave_restores_fail(fake_systemd):
    """--strict-wave 要能還原成嚴格檢查 —— 降級不是「永遠放過 wave」。"""
    fake_systemd["nssms-wave-send.timer"] = DEPLOYED_NOT_ENABLED
    hc.check_timers(strict_wave=True)
    assert timer_checks()["nssms-wave-send.timer"] == "FAIL"


def test_non_optional_timer_still_fails_when_disabled(fake_systemd):
    """降級只給 OPTIONAL_WAVE。非 optional 的 timer 沒 enable 就是真的有問題 ——
    那代表 install_timers 沒跑成功或有人手動 disable 掉了排程。"""
    fake_systemd["nssms-cleanup-old-files.timer"] = DEPLOYED_NOT_ENABLED
    hc.check_timers(strict_wave=False)
    assert timer_checks()["nssms-cleanup-old-files.timer"] == "FAIL"


def test_wave_enabled_but_failed_is_still_skip_in_lenient_mode(fake_systemd):
    """wave 真的壞掉時,非嚴格模式仍記 SKIP(與 evaluate_service 的既有語意一致),
    但 --strict-wave 要抓得到 —— 這一條把「可選」的邊界寫下來,免得日後誤以為
    非嚴格模式會替你發現 wave 的故障。"""
    fake_systemd["nssms-wave-send.timer"] = BROKEN_TIMER
    hc.check_timers(strict_wave=False)
    assert timer_checks()["nssms-wave-send.timer"] == "SKIP"

    hc.RESULTS.clear()
    hc.check_timers(strict_wave=True)
    assert timer_checks()["nssms-wave-send.timer"] == "FAIL"


def test_timers_list_covers_every_scheduler_timer(fake_systemd):
    """TIMERS 必須涵蓋 scheduler/timers/ 內每一支。

    同樣的斷言也住在 device_monitor/tests/test_integration.sh —— 那一份是從 scheduler
    那側檢查的,只有在三個專案都在場時才跑得到。這裡多釘一次,讓 sftp_transfer 自己的
    測試就能抓到「scheduler 新增了 timer 但這份清單忘了跟上」。

    scheduler 不在場時 skip:三個專案由 SFTP 各自獨立下載,不該讓「那個專案沒下載好」
    變成這支測試失敗。
    """
    timers_dir = hc.TIMERS_DIR
    if not timers_dir.is_dir():
        pytest.skip(f"scheduler 不在場:{timers_dir}")
    on_disk = {p.stem for p in timers_dir.glob("*.timer")}
    assert on_disk, f"{timers_dir} 內沒有任何 .timer"
    missing = on_disk - set(hc.TIMERS)
    assert not missing, f"TIMERS 沒涵蓋:{sorted(missing)}"


@requires_scheduler_units
def test_ipc3_n_a_timer_is_skip_when_absent(fake_systemd, monkeypatch, tmp_path):
    """IPC3 沒有 failover/web 工作負載；未安裝限制型 timer 是正確狀態。"""
    monkeypatch.setattr(hc, "USER_UNIT_DIR", tmp_path / "units")
    absent = {
        "LoadState": "not-found",
        "UnitFileState": "",
        "ActiveState": "inactive",
        "SubState": "dead",
        "Result": "success",
    }
    fake_systemd["nssms-download-photos.timer"] = absent
    fake_systemd["nssms-download-photos.service"] = absent

    hc.check_timers(strict_wave=False, role="ipc3")

    assert timer_checks()["nssms-download-photos.timer"] == "SKIP"
    assert timer_checks()["nssms-warm-env.timer"] == "PASS"


@requires_scheduler_units
def test_ipc3_n_a_timer_fails_if_still_active(fake_systemd, monkeypatch, tmp_path):
    """Bionic 曾忽略 ExecCondition；IPC3 上殘留且 active 的 timer 必須浮成 FAIL。"""
    monkeypatch.setattr(hc, "USER_UNIT_DIR", tmp_path / "units")
    fake_systemd["nssms-download-photos.timer"] = HEALTHY_TIMER
    fake_systemd["nssms-download-photos.service"] = HEALTHY_ONESHOT

    hc.check_timers(strict_wave=False, role="ipc3")

    assert timer_checks()["nssms-download-photos.timer"] == "FAIL"


def test_ipc3_identity_ignores_failover_flag(monkeypatch, tmp_path):
    vessel_info = tmp_path / "vessel.json"
    vessel_info.write_text(
        '{"vsl_name":"WH102","ipc":"IPC3","failover":true}', encoding="utf-8"
    )
    monkeypatch.setattr(hc, "VESSEL_INFO", vessel_info)
    monkeypatch.setattr(hc, "LEGACY_FAILOVER_STATE", tmp_path / "absent.json")
    monkeypatch.setattr(hc, "_COMPACT", True)
    hc.RESULTS.clear()

    vessel, role = hc.check_identity()

    assert (vessel, role) == ("WH102", "ipc3")
    takeover = next(c for c in hc.RESULTS if c.name == "接管狀態")
    assert takeover.status == "WARN"
    assert "忽略" in takeover.detail


def test_ipc3_heartbeat_probe_is_skip_without_config(monkeypatch, tmp_path):
    """IPC3 不需要 failover/config.json，更不應實際開 socket 探測。"""
    monkeypatch.setattr(hc, "FAILOVER_DIR", tmp_path / "missing-failover")
    monkeypatch.setattr(hc, "_COMPACT", True)
    hc.RESULTS.clear()

    hc.heartbeat_probe("ipc3")

    check = next(c for c in hc.RESULTS if c.name == "角色探針")
    assert check.status == "SKIP"
    assert "不參與" in check.detail


def test_unknown_role_still_checks_gated_timers(fake_systemd, monkeypatch, tmp_path):
    """身分檔缺席/壞掉時,限制型 unit 不可一律當成 N/A。

    role="unknown" 是 check_identity 讀不到身分檔時的回傳值。若那時把有 NSSMS-BaseIPC
    宣告的 unit 都判成 N/A,一台裝好的 ipc1 會被報成「N/A 卻殘留 unit,請重跑安裝器」——
    把操作者指向重裝正確的東西,而真正的問題(身分檔)已經另有一筆 FAIL 在記錄。
    """
    monkeypatch.setattr(hc, "USER_UNIT_DIR", tmp_path / "units")
    fake_systemd["nssms-download-photos.timer"] = HEALTHY_TIMER
    fake_systemd["nssms-download-photos.service"] = HEALTHY_ONESHOT

    hc.check_timers(strict_wave=False, role="unknown")

    assert timer_checks()["nssms-download-photos.timer"] == "PASS"


def test_takeover_role_keeps_base_ipc_applicability(fake_systemd, monkeypatch, tmp_path):
    """接管中的 ipc2emer 仍是實體 ipc2：照片同步照樣要跑（適用性是 failover-invariant）。"""
    monkeypatch.setattr(hc, "USER_UNIT_DIR", tmp_path / "units")
    fake_systemd["nssms-download-photos.timer"] = HEALTHY_TIMER
    fake_systemd["nssms-download-photos.service"] = HEALTHY_ONESHOT

    hc.check_timers(strict_wave=False, role="ipc2emer")

    assert timer_checks()["nssms-download-photos.timer"] == "PASS"


# ---- 船號閘門 NSSMS-Vessel -------------------------------------------------
# 不依賴真實的 scheduler/timers/：那份會隨 scheduler 的版本變，而這裡要驗的是判定邏輯。
# 母體寫在 tmp 裡，內容比照 scheduler 出貨的 nssms-remote-log-retention.service。
RETENTION = "nssms-remote-log-retention"


@pytest.fixture
def shore_only_unit(monkeypatch, tmp_path):
    """假的 scheduler 母體目錄，只放一支宣告 BaseIPC=ipc1 + Vessel=CLINK 的 timer。"""
    timers = tmp_path / "timers"
    timers.mkdir()
    (timers / f"{RETENTION}.service").write_text(
        "[Service]\nType=oneshot\n# NSSMS-BaseIPC=ipc1\n# NSSMS-Vessel=CLINK\n"
        "ExecStart=/bin/bash %h/nope.sh\n",
        encoding="utf-8",
    )
    (timers / f"{RETENTION}.timer").write_text("[Timer]\nOnCalendar=daily\n", encoding="utf-8")
    units = tmp_path / "units"
    units.mkdir()
    monkeypatch.setattr(hc, "TIMERS_DIR", timers)
    monkeypatch.setattr(hc, "SERVICES_DIR", tmp_path / "no-services")
    monkeypatch.setattr(hc, "USER_UNIT_DIR", units)
    return units


@pytest.mark.parametrize("vessel", ["WH325", "clink", "", "unknown"])
def test_shore_only_timer_is_skip_on_fleet_when_absent(fake_systemd, shore_only_unit, vessel):
    """船隊 IPC1 符合 BaseIPC=ipc1，但船號不符 → N/A；沒裝就是預期狀態。

    "clink" 驗逐字比對（與 require_vessel.sh 一致）；"" 與 "unknown"（check_identity 讀不到
    身分時的回傳值）驗讀不到船號時與安裝器同方向判 N/A,而不是要求安裝。
    """
    fake_systemd[f"{RETENTION}.timer"] = ABSENT_UNIT
    fake_systemd[f"{RETENTION}.service"] = ABSENT_UNIT

    hc.check_timers(strict_wave=False, role="ipc1", vessel=vessel)

    check = next(c for c in hc.RESULTS if c.section == "timers" and c.name == f"{RETENTION}.timer")
    assert check.status == "SKIP"
    assert "船號" in check.detail and "CLINK" in check.detail


def test_shore_only_timer_fails_if_still_installed_on_fleet(fake_systemd, shore_only_unit):
    """升級前裝上的那份若沒被收掉（install_timers 還沒在開機跑過），必須浮成 FAIL。"""
    (shore_only_unit / f"{RETENTION}.timer").write_text("x", encoding="utf-8")
    fake_systemd[f"{RETENTION}.timer"] = HEALTHY_TIMER
    fake_systemd[f"{RETENTION}.service"] = HEALTHY_ONESHOT

    hc.check_timers(strict_wave=False, role="ipc1", vessel="WH325")

    assert timer_checks()[f"{RETENTION}.timer"] == "FAIL"


def test_shore_only_timer_is_checked_normally_on_clink(fake_systemd, shore_only_unit):
    fake_systemd[f"{RETENTION}.timer"] = HEALTHY_TIMER
    fake_systemd[f"{RETENTION}.service"] = HEALTHY_ONESHOT

    hc.check_timers(strict_wave=False, role="ipc1", vessel="CLINK")

    assert timer_checks()[f"{RETENTION}.timer"] == "PASS"


def test_shore_only_timer_needs_both_gates(fake_systemd, shore_only_unit):
    """AND：船號符合但實體 IPC 不符，照樣 N/A（原因要指出是 IPC 而不是船號）。"""
    fake_systemd[f"{RETENTION}.timer"] = ABSENT_UNIT
    fake_systemd[f"{RETENTION}.service"] = ABSENT_UNIT

    hc.check_timers(strict_wave=False, role="ipc2", vessel="CLINK")

    check = next(c for c in hc.RESULTS if c.section == "timers" and c.name == f"{RETENTION}.timer")
    assert check.status == "SKIP"
    assert "ipc2" in check.detail and "船號" not in check.detail


def test_unit_sync_uses_vessel_gate(shore_only_unit, monkeypatch):
    """unit-sync 那一段與 timers 那一段必須用同一個判定，否則兩段互相矛盾。"""
    monkeypatch.setattr(hc, "_COMPACT", True)
    hc.RESULTS.clear()

    hc.check_unit_sources(role="ipc1", vessel="WH325")

    sync = {c.name: c for c in hc.RESULTS if c.section == "unit-sync"}
    assert sync[f"{RETENTION}.timer"].status == "SKIP"
    assert sync[f"{RETENTION}.service"].status == "SKIP"
    assert "船號" in sync[f"{RETENTION}.service"].detail


def test_vessel_contract_takes_last_line(tmp_path):
    """與 install_timers.sh 的 `sed -n ... | tail -1` 一致：重複宣告時以最後一行為準。"""
    unit = tmp_path / "x.service"
    unit.write_text("# NSSMS-Vessel=WH325\n# NSSMS-Vessel=CLINK, WH101\n", encoding="utf-8")
    assert hc.unit_vessels(unit) == {"CLINK", "WH101"}
    assert hc.unit_vessels(None) == set()


@pytest.mark.skipif(
    not (hc.SCHEDULER_DIR / "services" / "require_vessel.sh").is_file(),
    reason="scheduler 尚未出貨 require_vessel.sh",
)
@pytest.mark.parametrize("vessel,expect_na", [
    ("CLINK", False), ("WH325", True), ("clink", True), ("", True),
])
def test_vessel_gate_agrees_with_installer(tmp_path, monkeypatch, shore_only_unit, vessel, expect_na):
    """跨 repo 契約：巡檢與 scheduler 的 require_vessel.sh 對同一個身分必須給同一個答案。"""
    info = tmp_path / "vessel.json"
    info.write_text(
        '{"ipc":"IPC-1"%s}' % (', "vsl_name":"%s"' % vessel if vessel else ""),
        encoding="utf-8",
    )
    rc = subprocess.run(
        ["bash", str(hc.SCHEDULER_DIR / "services" / "require_vessel.sh"), "CLINK"],
        env=dict(os.environ, VESSEL_INFO_PATH=str(info)),
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    ).returncode
    installer_na = rc == 1
    checker_na = hc.unit_na_reason(f"{RETENTION}.service", "ipc1", vessel) is not None
    assert installer_na == expect_na
    assert checker_na == installer_na


# ---- 船號排除 NSSMS-ExceptVessel -------------------------------------------
# NSSMS-Vessel 的反面：全船隊裝、列出的船不裝。母體比照 scheduler 出貨的 nssms-reboot.service。
REBOOT = "nssms-reboot"


@pytest.fixture
def fleet_wide_unit(monkeypatch, tmp_path):
    """假的 scheduler 母體目錄，只放一支宣告 ExceptVessel=CLINK 的 timer。"""
    timers = tmp_path / "timers"
    timers.mkdir()
    (timers / f"{REBOOT}.service").write_text(
        "[Service]\nType=oneshot\n# NSSMS-ExceptVessel=CLINK\n"
        "ExecStart=/usr/bin/sudo -n /bin/systemctl reboot\n",
        encoding="utf-8",
    )
    (timers / f"{REBOOT}.timer").write_text("[Timer]\nOnCalendar=*-*-1/5 04:00:00\n", encoding="utf-8")
    units = tmp_path / "units"
    units.mkdir()
    monkeypatch.setattr(hc, "TIMERS_DIR", timers)
    monkeypatch.setattr(hc, "SERVICES_DIR", tmp_path / "no-services")
    monkeypatch.setattr(hc, "USER_UNIT_DIR", units)
    return units


def test_excepted_timer_is_skip_on_clink_when_absent(fake_systemd, fleet_wide_unit):
    """開發機不裝 reboot timer 是預期狀態，不是缺件。"""
    fake_systemd[f"{REBOOT}.timer"] = ABSENT_UNIT
    fake_systemd[f"{REBOOT}.service"] = ABSENT_UNIT

    hc.check_timers(strict_wave=False, role="ipc1", vessel="CLINK")

    check = next(c for c in hc.RESULTS if c.section == "timers" and c.name == f"{REBOOT}.timer")
    assert check.status == "SKIP"
    assert "排除" in check.detail and "CLINK" in check.detail


def test_excepted_timer_fails_if_still_installed_on_clink(fake_systemd, fleet_wide_unit):
    """升級前裝上的那份若沒被收掉（install_timers 還沒跑過），必須浮成 FAIL。"""
    (fleet_wide_unit / f"{REBOOT}.timer").write_text("x", encoding="utf-8")
    fake_systemd[f"{REBOOT}.timer"] = HEALTHY_TIMER
    fake_systemd[f"{REBOOT}.service"] = HEALTHY_ONESHOT

    hc.check_timers(strict_wave=False, role="ipc1", vessel="CLINK")

    assert timer_checks()[f"{REBOOT}.timer"] == "FAIL"


@pytest.mark.parametrize("vessel", ["WH325", "clink", "", "unknown"])
def test_excepted_timer_is_required_elsewhere(fake_systemd, fleet_wide_unit, vessel):
    """船隊照常要求安裝。"clink" 驗逐字比對;"" 與 "unknown"（check_identity 讀不到身分時的
    回傳值）驗讀不到船號時當一般船 —— 與 NSSMS-Vessel 相反,與安裝器的 --except 一致。"""
    fake_systemd[f"{REBOOT}.timer"] = ABSENT_UNIT
    fake_systemd[f"{REBOOT}.service"] = ABSENT_UNIT

    hc.check_timers(strict_wave=False, role="ipc1", vessel=vessel)

    assert timer_checks()[f"{REBOOT}.timer"] == "FAIL"


def test_excepted_timer_is_checked_normally_on_fleet(fake_systemd, fleet_wide_unit):
    hc.check_timers(strict_wave=False, role="ipc1", vessel="WH325")

    assert timer_checks()[f"{REBOOT}.timer"] == "PASS"


def test_unit_sync_uses_except_gate(fleet_wide_unit, monkeypatch):
    """unit-sync 那一段與 timers 那一段必須用同一個判定，否則兩段互相矛盾。"""
    monkeypatch.setattr(hc, "_COMPACT", True)
    hc.RESULTS.clear()

    hc.check_unit_sources(role="ipc1", vessel="CLINK")

    sync = {c.name: c for c in hc.RESULTS if c.section == "unit-sync"}
    assert sync[f"{REBOOT}.timer"].status == "SKIP"
    assert sync[f"{REBOOT}.service"].status == "SKIP"
    assert "排除" in sync[f"{REBOOT}.service"].detail


def test_except_contract_takes_last_line(tmp_path):
    """與 install_timers.sh 的 `sed -n ... | tail -1` 一致：重複宣告時以最後一行為準。"""
    unit = tmp_path / "x.service"
    unit.write_text("# NSSMS-ExceptVessel=WH325\n# NSSMS-ExceptVessel=CLINK, WH101\n",
                    encoding="utf-8")
    assert hc.unit_except_vessels(unit) == {"CLINK", "WH101"}
    assert hc.unit_except_vessels(None) == set()
    # 兩個註記互不干擾:限定那道讀不到排除的內容。
    assert hc.unit_vessels(unit) == set()


def _installer_supports_except():
    checker = hc.SCHEDULER_DIR / "services" / "require_vessel.sh"
    try:
        return "--except" in checker.read_text(encoding="utf-8")
    except OSError:
        return False


@pytest.mark.skipif(not _installer_supports_except(),
                    reason="scheduler 的 require_vessel.sh 尚未支援 --except(v0.64.0 起)")
@pytest.mark.parametrize("vessel,expect_na", [
    ("CLINK", True), ("WH325", False), ("clink", False), ("", False),
])
def test_except_gate_agrees_with_installer(tmp_path, fleet_wide_unit, vessel, expect_na):
    """跨 repo 契約：巡檢與 scheduler 的 require_vessel.sh --except 對同一個身分必須給同一個答案。"""
    info = tmp_path / "vessel.json"
    info.write_text(
        '{"ipc":"IPC-1"%s}' % (', "vsl_name":"%s"' % vessel if vessel else ""),
        encoding="utf-8",
    )
    rc = subprocess.run(
        ["bash", str(hc.SCHEDULER_DIR / "services" / "require_vessel.sh"), "--except", "CLINK"],
        env=dict(os.environ, VESSEL_INFO_PATH=str(info)),
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    ).returncode
    installer_na = rc == 1
    checker_na = hc.unit_na_reason(f"{REBOOT}.service", "ipc1", vessel) is not None
    assert installer_na == expect_na
    assert checker_na == installer_na


def _fake_run(returncode, stdout="", stderr=""):
    def runner(cmd, timeout=15):
        return subprocess.CompletedProcess(cmd, returncode, stdout, stderr)
    return runner


def test_sudoers_check_accepts_the_shipped_whitelist(monkeypatch, tmp_path):
    """白名單的指令路徑是跨 repo 契約：scheduler 那份改了,這支巡檢必須跟著。

    sudo 是逐字比對指令路徑的,所以「巡檢期待的字串」與「scheduler 出貨的白名單」一旦
    分岔,不是巡檢誤報 FAIL,就是巡檢對真正的錯誤路徑蓋章 PASS（WH102-3 就是後者：
    白名單寫 /usr/bin/systemctl,而 Bionic 只有 /bin/systemctl）。
    """
    sudoers_src = hc.SCHEDULER_DIR / "etc" / "nssms-scheduler.sudoers"
    if not sudoers_src.is_file():
        pytest.skip(f"scheduler 不在場:{sudoers_src}")
    placeholder = tmp_path / "nssms-scheduler"
    placeholder.write_text("", encoding="utf-8")
    monkeypatch.setattr(hc, "SUDOERS_FILE", placeholder)
    monkeypatch.setattr(hc, "_COMPACT", True)
    monkeypatch.setattr(
        hc, "run", _fake_run(0, sudoers_src.read_text(encoding="utf-8"))
    )
    hc.RESULTS.clear()

    hc.check_sudoers()

    check = next(c for c in hc.RESULTS if c.name == "NOPASSWD 白名單")
    assert check.status == "PASS", check.detail


STALE_WHITELIST = (
    "  (root) NOPASSWD: /usr/bin/systemctl reboot, "
    "/usr/bin/teamviewer daemon restart\n"
)


def _stale_whitelist_check(monkeypatch, tmp_path, legacy_path):
    placeholder = tmp_path / "nssms-scheduler"
    placeholder.write_text("", encoding="utf-8")
    monkeypatch.setattr(hc, "SUDOERS_FILE", placeholder)
    monkeypatch.setattr(hc, "LEGACY_SYSTEMCTL", legacy_path)
    monkeypatch.setattr(hc, "_COMPACT", True)
    monkeypatch.setattr(hc, "run", _fake_run(0, STALE_WHITELIST))
    hc.RESULTS.clear()

    hc.check_sudoers()

    return next(c for c in hc.RESULTS if c.name == "NOPASSWD 白名單")


def test_stale_whitelist_is_only_drift_where_the_old_path_exists(monkeypatch, tmp_path):
    """Jammy:sudo 比對前會解符號連結,舊拼法仍放行得了 unit 的 /bin/systemctl。

    實測(sudo 1.9.9、/bin -> usr/bin、裝著舊白名單):`sudo -l /bin/systemctl reboot`
    回報的是白名單那條 `/usr/bin/systemctl reboot`,而參數改成沒放行的 `restart foo`
    就退回原樣回印 —— 證明命中的是那條規則,不是 fallthrough。所以只吃 OTA 的機器
    不會壞;報 FAIL 只會讓它們固定紅一條,把真正的故障蓋掉。
    """
    legacy = tmp_path / "systemctl"
    legacy.write_text("", encoding="utf-8")

    check = _stale_whitelist_check(monkeypatch, tmp_path, legacy)

    assert check.status == "WARN"
    assert "deploy_offline.sh" in check.detail


def test_stale_whitelist_is_a_real_failure_where_the_old_path_is_absent(
    monkeypatch, tmp_path
):
    """Bionic 沒有 usr-merge:/usr/bin/systemctl 不存在,sudo 無從比對 → 真的壞掉。"""
    check = _stale_whitelist_check(monkeypatch, tmp_path, tmp_path / "absent-systemctl")

    assert check.status == "FAIL"
    assert "/usr/bin/systemctl" in check.detail
    assert "deploy_offline.sh" in check.detail


def test_timezone_falls_back_to_etc_timezone(monkeypatch, tmp_path):
    """Bionic 的 systemd 237 沒有 `timedatectl show`,不該讓報告固定印 unknown。"""
    monkeypatch.setattr(hc, "run", _fake_run(1, "", "Unknown command verb show."))
    etc_timezone = tmp_path / "timezone"
    etc_timezone.write_text("Asia/Taipei\n", encoding="utf-8")
    monkeypatch.setattr(hc, "ETC_TIMEZONE", etc_timezone)

    assert hc.detect_timezone() == "Asia/Taipei"


def test_timezone_falls_back_to_localtime_symlink(monkeypatch, tmp_path):
    monkeypatch.setattr(hc, "run", _fake_run(1, "", "Unknown command verb show."))
    monkeypatch.setattr(hc, "ETC_TIMEZONE", tmp_path / "absent")
    localtime = tmp_path / "localtime"
    localtime.symlink_to("/usr/share/zoneinfo/Asia/Taipei")
    monkeypatch.setattr(hc, "ETC_LOCALTIME", localtime)

    assert hc.detect_timezone() == "Asia/Taipei"


def test_timezone_reports_unknown_when_nothing_answers(monkeypatch, tmp_path):
    monkeypatch.setattr(hc, "run", _fake_run(1, "", "Unknown command verb show."))
    monkeypatch.setattr(hc, "ETC_TIMEZONE", tmp_path / "absent")
    monkeypatch.setattr(hc, "ETC_LOCALTIME", tmp_path / "absent-localtime")

    assert hc.detect_timezone() == "unknown"


# ---------------------------------------------------------------------------
# unit 執行腳本完整性(check_exec_scripts)
#
# 被截成 0 byte 的 .sh / .py 執行起來 rc=0:systemd 照樣 success,failed units 與
# 「最近執行結果」都看不出來。lib/unit_log.sh 只擋得住經過它的幾支 unit,這一節涵蓋全部。
# ---------------------------------------------------------------------------

def _write(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")
    return path


def _fake_scheduler(monkeypatch, tmp_path):
    sched = tmp_path / "scheduler"
    monkeypatch.setattr(hc, "SCHEDULER_DIR", sched)
    monkeypatch.setattr(hc, "TIMERS_DIR", sched / "timers")
    monkeypatch.setattr(hc, "SERVICES_DIR", sched / "services")
    monkeypatch.setattr(hc, "BOOT_UNIT_SOURCE", sched / "boot" / "nssms-boot.service")
    monkeypatch.setattr(hc, "record", lambda *a: hc.RESULTS.append(hc.Check(*a)))
    monkeypatch.setattr(hc, "heading", lambda *a: None)
    hc.RESULTS.clear()
    return sched


def test_parse_exec_scripts_covers_pre_wrapped_and_prefixed(tmp_path):
    unit = _write(tmp_path / "x.service", "\n".join([
        "[Service]",
        "ExecStartPre=/bin/sleep 20",
        "ExecStartPre=-/bin/bash %h/s/heal.sh --heal-only",
        "ExecStart=/bin/bash /s/lib/unit_log.sh name /bin/bash /s/deploy/deploy_offline.sh --unattended",
        "ExecStart=/usr/bin/python3 /s/script/probe.py",
        "ExecStartPost=/bin/bash /s/lib/unit_log.sh again",   # 重複出現只收一次
        "# ExecStart=/bin/bash /s/commented.sh",
    ]))
    got = [str(p) for p in hc.parse_exec_scripts(unit)]
    assert got == [
        str(Path.home() / "s" / "heal.sh"),
        "/s/lib/unit_log.sh",
        "/s/deploy/deploy_offline.sh",
        "/s/script/probe.py",
    ]


def test_script_defect_flags_only_silent_failures(tmp_path):
    good = _write(tmp_path / "good.sh", "#!/bin/bash\nif true; then echo ok; fi\n")
    empty_sh = _write(tmp_path / "empty.sh", "")
    empty_py = _write(tmp_path / "empty.py", "")
    cut = _write(tmp_path / "cut.sh", "#!/bin/bash\nif true; then\n  echo half\n")
    broken_py = _write(tmp_path / "broken.py", "def f(:\n")
    assert hc.script_defect(good) is None
    assert "空檔" in hc.script_defect(empty_sh)
    assert "空檔" in hc.script_defect(empty_py)
    assert "bash -n" in hc.script_defect(cut)
    # 語法壞掉的 .py 自己會非 0 結束(不是無聲的);不存在由 ExecStart 目標那一節負責
    assert hc.script_defect(broken_py) is None
    assert hc.script_defect(tmp_path / "absent.sh") is None


def test_check_exec_scripts_fails_every_kind_of_unit(monkeypatch, tmp_path):
    sched = _fake_scheduler(monkeypatch, tmp_path)
    ok = _write(tmp_path / "bin" / "ok.sh", "#!/bin/bash\necho ok\n")
    empty = _write(tmp_path / "bin" / "empty.py", "")
    cut = _write(tmp_path / "bin" / "cut.sh", "if true; then\n")
    _write(sched / "boot" / "nssms-boot.service",
           "ExecStartPre=-/bin/bash {}\nExecStart=/bin/bash {}\n".format(cut, ok))
    _write(sched / "services" / "nssms-x.service", "ExecStart=/usr/bin/python3 {}\n".format(empty))
    _write(sched / "timers" / "{}.service".format(hc.TIMERS[0]), "ExecStart=/bin/bash {}\n".format(ok))

    hc.check_exec_scripts("ipc1", "WH289")
    fails = {c.name: c.detail for c in hc.RESULTS if c.section == "scripts" and c.status == "FAIL"}
    assert set(fails) == {"nssms-boot.service", "nssms-x.service"}
    assert "bash -n" in fails["nssms-boot.service"] and "cut.sh" in fails["nssms-boot.service"]
    assert "空檔" in fails["nssms-x.service"]
    assert not any(c.status == "PASS" for c in hc.RESULTS if c.section == "scripts")


def test_check_exec_scripts_passes_and_skips_not_applicable(monkeypatch, tmp_path):
    sched = _fake_scheduler(monkeypatch, tmp_path)
    ok = _write(tmp_path / "bin" / "ok.sh", "#!/bin/bash\necho ok\n")
    empty = _write(tmp_path / "bin" / "empty.sh", "")
    _write(sched / "services" / "nssms-a.service", "ExecStart=/bin/bash {}\n".format(ok))
    # 本機(ipc1)不適用的 unit:它的腳本壞不壞與這台無關,不報
    _write(sched / "services" / "nssms-b.service",
           "# NSSMS-BaseIPC=ipc2\nExecStart=/bin/bash {}\n".format(empty))

    hc.check_exec_scripts("ipc1", "WH289")
    scripts = [c for c in hc.RESULTS if c.section == "scripts"]
    assert [c.status for c in scripts] == ["PASS"]
    assert "1 支 unit" in scripts[0].detail and "1 個腳本" in scripts[0].detail


def test_check_exec_scripts_runs_in_main_after_timers():
    source = Path(hc.__file__).read_text(encoding="utf-8")
    main = source[source.index("def main()"):]
    assert main.index("check_timers(") < main.index("check_exec_scripts(role, vessel)")


@pytest.mark.skipif(not hc.TIMERS_DIR.is_dir(), reason="scheduler 不在場:{}".format(hc.TIMERS_DIR))
def test_real_units_have_no_broken_scripts(monkeypatch):
    """對真實的 scheduler unit 跑一次:不能有誤報(否則每天的部署巡檢都會紅)。"""
    monkeypatch.setattr(hc, "record", lambda *a: hc.RESULTS.append(hc.Check(*a)))
    monkeypatch.setattr(hc, "heading", lambda *a: None)
    hc.RESULTS.clear()
    hc.check_exec_scripts("ipc1", "")
    assert [c.status for c in hc.RESULTS if c.section == "scripts"] == ["PASS"]


# ---------------------------------------------------------------------------
# 第四道閘門:依船策略停用(scheduler docs/vessel-policy.md)
# ---------------------------------------------------------------------------
# 安裝器(install_timers.sh / install_services.sh,以及每日補裝的 install_services.sh
# --policy-off)把策略停用的 unit 判 N/A、停用並移除。巡檢不看的話,每台被策略停用的機器
# 都會被報成「尚未安裝」FAIL —— 2026-12 船隊預設停用 ECDIS 截圖之後就是全船隊一起紅。


@pytest.fixture(autouse=True)
def _no_host_policy(monkeypatch, tmp_path_factory):
    """預設不讀這台機器真實的策略:CLINK 與船上都有策略檔,測試結果不能跟著它飄。
    要測策略的測試自己把 POLICY_CHECKER 換成假的判定腳本(fake_policy)。"""
    monkeypatch.setattr(hc, "POLICY_CHECKER", tmp_path_factory.mktemp("nopolicy") / "absent.sh")


@pytest.fixture
def fake_policy(monkeypatch, tmp_path):
    """假的 require_policy.sh:$POLICY_OFF 列的 unit 回 1 並印原因,其他回 0;
    呼叫的參數記在 calls 檔(驗船名有沒有傳)。"""
    calls = tmp_path / "policy.calls"
    script = tmp_path / "require_policy.sh"
    script.write_text(
        '#!/usr/bin/env bash\n'
        'printf "%s\\n" "$*" >> "{calls}"\n'
        'case " $POLICY_OFF " in *" $1 "*) echo "依船策略停用(第 11 版)"; exit 1 ;; esac\n'
        'exit 0\n'.format(calls=calls),
        encoding="utf-8",
    )
    monkeypatch.setattr(hc, "POLICY_CHECKER", script)
    return calls


def test_policy_reason_reports_checker_line(fake_policy, monkeypatch):
    monkeypatch.setenv("POLICY_OFF", "nssms-x.service")
    assert hc.unit_policy_reason("nssms-x.service", "WH502") == "依船策略停用(第 11 版),為 N/A"
    assert hc.unit_policy_reason("nssms-y.service", "WH502") is None
    assert fake_policy.read_text(encoding="utf-8").splitlines()[0] == "nssms-x.service WH502"


def test_policy_reason_does_not_pass_unknown_vessel(fake_policy, monkeypatch):
    """讀不到船號("" / "unknown")就不傳,讓 require_policy.sh 自己讀身分檔(與安裝器相同)。"""
    monkeypatch.setenv("POLICY_OFF", "")
    hc.unit_policy_reason("nssms-x.service", "unknown")
    hc.unit_policy_reason("nssms-x.service", "")
    assert fake_policy.read_text(encoding="utf-8").splitlines() == ["nssms-x.service"] * 2


@pytest.mark.parametrize("body", ["exit 2", "exit 255", "sleep 0; exit 0", "kill -9 $$"])
def test_policy_reason_fails_open(monkeypatch, tmp_path, body):
    """判定腳本出任何錯都當成沒被策略停用 —— 方向與 require_policy.sh 自己相同。"""
    script = tmp_path / "require_policy.sh"
    script.write_text("#!/usr/bin/env bash\n{}\n".format(body), encoding="utf-8")
    monkeypatch.setattr(hc, "POLICY_CHECKER", script)
    assert hc.unit_policy_reason("nssms-x.service", "WH502") is None


def test_policy_reason_without_checker_is_none():
    """舊版 scheduler 沒有 require_policy.sh:巡檢的判定與改版前完全相同。"""
    assert hc.unit_policy_reason("nssms-x.service", "WH502") is None


@pytest.fixture
def one_service(monkeypatch, tmp_path):
    services = tmp_path / "services"
    services.mkdir()
    (services / "nssms-ecdis-rtsp-capture.service").write_text(
        "[Service]\nType=simple\n# NSSMS-BaseIPC=ipc1\nExecStart=/bin/bash %h/nope.sh\n",
        encoding="utf-8",
    )
    units = tmp_path / "units"
    units.mkdir()
    monkeypatch.setattr(hc, "SERVICES_DIR", services)
    monkeypatch.setattr(hc, "TIMERS_DIR", tmp_path / "no-timers")
    monkeypatch.setattr(hc, "TIMERS", [])
    monkeypatch.setattr(hc, "USER_UNIT_DIR", units)
    monkeypatch.setattr(hc, "_COMPACT", True)
    hc.RESULTS.clear()
    return units


def test_unit_sync_policy_off_and_absent_is_skip(one_service, fake_policy, monkeypatch):
    monkeypatch.setenv("POLICY_OFF", "nssms-ecdis-rtsp-capture.service")
    hc.check_unit_sources(role="ipc1", vessel="WH502")
    sync = {c.name: c for c in hc.RESULTS if c.section == "unit-sync"}
    check = sync["nssms-ecdis-rtsp-capture.service"]
    assert check.status == "SKIP", check.detail
    assert "依船策略停用" in check.detail and "符合預期" in check.detail


def test_unit_sync_policy_off_but_still_installed_fails(one_service, fake_policy, monkeypatch):
    """策略停用卻還裝著:安裝器沒收掉它,要紅(與 BaseIPC N/A 卻殘留同一個判讀)。"""
    monkeypatch.setenv("POLICY_OFF", "nssms-ecdis-rtsp-capture.service")
    (one_service / "nssms-ecdis-rtsp-capture.service").write_text("x", encoding="utf-8")
    hc.check_unit_sources(role="ipc1", vessel="WH502")
    sync = {c.name: c for c in hc.RESULTS if c.section == "unit-sync"}
    assert sync["nssms-ecdis-rtsp-capture.service"].status == "FAIL"


def test_unit_sync_without_policy_still_requires_install(one_service, fake_policy, monkeypatch):
    monkeypatch.setenv("POLICY_OFF", "")
    hc.check_unit_sources(role="ipc1", vessel="WH502")
    sync = {c.name: c for c in hc.RESULTS if c.section == "unit-sync"}
    check = sync["nssms-ecdis-rtsp-capture.service"]
    assert check.status == "FAIL" and "尚未安裝" in check.detail


def test_base_ipc_gate_is_checked_before_policy(one_service, fake_policy, monkeypatch):
    """前三道已經判 N/A 的不必再問策略(每支 unit 一次 bash,巡檢要快)。"""
    monkeypatch.setenv("POLICY_OFF", "nssms-ecdis-rtsp-capture.service")
    assert "ipc3" in hc.unit_na_reason("nssms-ecdis-rtsp-capture.service", "ipc3", "WH502")
    assert not fake_policy.exists()
