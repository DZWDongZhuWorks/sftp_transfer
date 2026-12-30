#!/usr/bin/env bash
#
# deploy_offline.sh — 船機的唯一一次人工安裝入口
# ---------------------------------------------------------------------------
# 這支腳本是船機唯一的一次性人工安裝入口。雙平台相容層只負責以
# deploy/platforms/<profile>/debs 離線補齊 tmux；Python 沿用船端既有預安裝，
# 不攜帶、安裝或限制 Python runtime 版本。階段 C 的 SFTP OTA 只走內部網路。
#
# 三個階段:
#
#   A. 一次性人工設定(**所有需要你輸入的東西都集中在這裡**)
#      1) 船舶身分檔 share/.env/vessel_basic_info.json(vsl_name / ipc)
#         —— 順便偵測殘留的接管旗標與舊格式 failover_state.json
#      2) install_autostart.sh   → nssms-boot.service + linger
#      3) 舊 clink_* 遷移        → 停用/移除三支 system unit + 加入 gpio 群組(需密碼)
#         **必須排在 7) 之前**:舊 clink_alarm_controller / clink_board_server 還活著時,
#         新的 nssms-alarm-controller / nssms-board-server 會撞 port 起不來。
#      4) install_docker_group.sh → 把使用者加進 docker 群組(需密碼)。web 平台
#         (start_web_docker.sh)跑在 systemd user session 裡、無法輸入 sudo 密碼,
#         所以「免 sudo 使用 docker」是它能開機自啟的前提。群組變更需重開機才生效。
#     4b) 無人值守開機的兩個前提(兩支都需密碼,兩支都要重開機才驗得出來):
#         install_udisks_mount_policy.sh → 資料碟掛載的 polkit 授權(預設 Y)
#         install_gdm_autologin.sh       → GDM 自動登入(預設 Y;全船隊都該是開的)
#         兩支修的是同一件事的兩半:開機那一刻沒有人登入圖形桌面。
#      5~7) 以下三步由**同一個問題**一併決定(它們是一個概念單位:週期排程與 ipc 接管):
#         5) install_timers.sh      → 週期排程 timer（依實體 IPC 篩選）
#         6) sudoers 白名單         → reboot / teamviewer 需要(這一步要輸入一次密碼)
#         7) install_services.sh    → 4 支常駐服務:heartbeat(雙向心跳/接管)、
#                                     alarm-controller / board-server / button(綁實體 IPC-1)
#      8) install_tmux_offline.sh → 以平台 profile 的 debs/ 離線補齊 tmux(需密碼)。
#         **必須排在 10) 之前**:10) 的提示要據此警告「缺 tmux 時 session 型專案全起不來」。
#         scheduler 的每一支 start_*.sh 都靠 tmux new-session,啟動器也靠 tmux has-session
#         對帳 —— 少了它,啟動流程會一項一項 exit 2,而船上又沒有網路可以 apt install。
#     8a) scheduler 的 install_apt_repair.sh → 用岸端備好的 deb 補回斷掉的 apt 依賴(需密碼;
#         不問 [Y/n])。要不要修由依船策略 apt_repair 決定(預設關);deb 由 scheduler 的
#         nssms-apt-repair-fetch 先下載並驗證。**必須排在 8b) 之前**:apt 依賴斷掉時任何 apt
#         安裝都會失敗,TeamViewer 更新就是被它擋下的。規格:scheduler/docs/apt-health.md §5。
#     8b) scheduler 的 install_teamviewer.sh → 把 TeamViewer 更新到 scheduler
#         etc/teamviewer_update.json 指定的版本(需密碼;不問 [Y/n])。要不要更新由岸端的
#         依船策略 teamviewer_update 決定(預設關,這一步就什麼都不做);deb 由 scheduler 的
#         nssms-teamviewer-fetch 先下載並驗證。規格:scheduler/docs/teamviewer-update.md。
#     8c) scheduler 的 install_gnome_tracker_off.sh → 依船策略 gnome_tracker_off 停用(或恢復)
#         GNOME 的檔案索引器 tracker(systemctl --user,不需要密碼)。理由:scheduler 的
#         docs/health-recorder.md §0.1 —— 主碟 eMMC 的寫回逾時都緊跟在 tracker 結束之後。
#     8d) install_ffmpeg_offline.sh → 把 static/ffmpeg/ 的 musl 完全靜態 ffmpeg / ffprobe 裝到
#         /usr/local/bin(需密碼;不問 [Y/n];全船帳號共用)。radar 長錄影要它的 libx264rgb;
#         船上沒有網路可以 apt install。不是部署的必要條件:失敗只記錄,不中止。
#     8e) scheduler 的 cleanup_legacy_ipc3.sh → 18.04 / mic-730ai 的 IPC-3 清掉舊 crontab 與
#         巢狀的舊 WH_system(不需要密碼;只在 --unattended 做,人工部署只回報)。
#         另有一次性的 scheduler/gangway_snapshot_once.sh(IPC-3 截舷梯等攝影機並回傳),
#         排在 --unattended 的最後、總結之前(要連攝影機,可能跑好幾分鐘)。
#      9) install_setup_ssh_key.sh → 照片同步的免密碼登入(**僅實體 IPC-2**)。
#         這一步輸入的是**遠端主機的密碼**(給 ssh-copy-id),不是本機 sudo。
#         nssms-download-photos.timer 每 4 小時跑 script/download_photos.sh,而它以
#         BatchMode=yes 連線 —— 沒金鑰就是立刻失敗,不會有人在旁邊輸入密碼。
#     10) 詢問「之後要不要立即執行完整啟動流程」——**只問，執行在階段 C**
#      這一段結束後會印「以下不再需要任何輸入」,操作者可以離開終端機。
#
# 實作對應:上面這份大綱就是檔尾 main() 的內容,一行一個 stage_* 函式。改流程請同時改
# 兩邊 —— 或者只讀 main(),它才是權威。
#
#   B. sftp_transfer 專屬 venv(離線、無人干預)
#      wheelhouse + MANIFEST.txt sha256 校驗 → virtualenv → pip --no-index → 匯入驗證
#      路徑預設 ~/venv/wanhai_nssms/share/sftp_transfer(與 radar / SHM 的慣例一致)
#
#   C. 完整啟動流程與驗證(無人干預)
#      reboot_launcher.sh:掛載資料碟 → update_booster(SFTP 拉最新程式碼)→ 依角色安裝
#      各專案環境並啟動服務 → 然後才跑 health_check 與 automation_health_check
#      (順序是刻意的:啟動要在 venv 之後——SFTP 下載要用它;要在巡檢之前——服務起來後
#       那份巡檢才第一次真的有意義)
#      可用 --no-launch 關閉;選 n 也不會壞,下次開機 nssms-boot 會跑同一支啟動器。
#
# tmux 離線安裝目標：Ubuntu 18.04 / 22.04 ARM64。Python 沿用主機預安裝。
#
# 用法：
#   ./deploy_offline.sh                 # 建立/更新專屬 venv，安裝執行期相依 + 測試堆疊（預設）
#   ./deploy_offline.sh --skip-tests    # 不安裝 pytest 測試堆疊，健康檢查也略過單元測試
#   ./deploy_offline.sh --with-tests    # （保留相容；現為預設，明確要求安裝測試堆疊）
#   ./deploy_offline.sh --recreate      # 砍掉重建 venv（乾淨安裝）
#   ./deploy_offline.sh --no-health-check # 部署後不自動執行能力／自動化健康檢查
#   ./deploy_offline.sh --no-launch      # 部署後不執行啟動流程（不下載程式碼、不啟動服務）
#   ./deploy_offline.sh --check-only    # 驗證平台與 tmux payload，不安裝、不修改 HOME/systemd/dpkg
#   ./deploy_offline.sh --venv /path/to/venv        # 自訂 venv 路徑
#   ./deploy_offline.sh --python /path/python # 指定船端既有的 Python
#   ./deploy_offline.sh --sudo-pass-file <路徑>  # 指定本機 sudo 的密碼檔
#   ./deploy_offline.sh --ssh-pass-file  <路徑>  # 指定遠端主機(A9)的密碼檔
#   ./deploy_offline.sh --unattended             # 每日自動補裝（由 timer 呼叫，見下）
#
# 每日自動補裝(--unattended):
#   OTA 只送程式碼，不送安裝動作。update_booster 會把最新的這支腳本拉到船上，但沒有
#   任何東西會去執行它;開機時的 `update_booster --apply-only` 也只重跑三支安裝器
#   (install_timers / install_autostart / install_services)。所以**後續新增的、需要
#   root 的一次性設定**——clink 遷移 + gpio 群組、docker 群組、udisks 掛載授權、
#   GDM 自動登入、tmux 離線補齊、sudoers 白名單、TeamViewer 更新——永遠傳不到已部署的船上,除非有人
#   再跑一次這支腳本。`stage_scheduler_units` 那段 sudoers 的歷史教訓就是這個形狀。
#
#   --unattended 就是那個缺口的補丁,由 scheduler 的 nssms-deploy-reconcile.timer
#   每天呼叫一次。它與人工部署跑的是**同一份** stage 清單 —— 所以日後新增一個安裝
#   項目,只要在這支腳本裡加一個 stage,它就會隨 OTA 散到全船隊並自動套用。
#
#   與人工部署的差異(其餘完全相同):
#     * 隱含 --no-launch:絕不碰階段 C(啟動流程),也就不會去搶 launcher 的鎖
#     * 不跑常駐服務的完整安裝:install_services.sh 是無條件 restart,每天呼叫等於每天重啟
#       heartbeat / alarm-controller / board-server / button。那一項由開機時的
#       update_booster 負責(nssms-reboot 每 5 天,最壞 5 天內收斂)。只跑
#       `install_services.sh --policy-off`:停用依船策略停用的服務(只停不起、其他不碰),
#       讓岸端停用一支常駐服務約一天內生效,而不是等下一次開機
#     * 跳過 health_check.py(它跑 pytest 與真正的 SFTP 連線,對每日排程太重)
#     * 不寫 transcript:改由 unit 外層的 lib/unit_log.sh 輪替(每日 + 14 代)
#     * 身分檔無效時中止:沒有身分就判不出實體 IPC,會在錯的機器上裝錯的東西
#     * 單項失敗不中止整輪(tmux、preflight)——記錄下來,其餘照巡
#
#   離開碼:
#     0  全部就緒或已補齊
#     1  有項目做了但失敗(要修的是那支安裝器)
#     2  參數錯(例如與 --check-only 併用)
#     3  有項目因為拿不到 sudo 而沒做(要修的是密碼檔,見下一節)
#   非 0 會讓 systemd 把 unit 標成 failed —— 那是岸上唯一看得到的訊號,因為船上的
#   deploy/logs/ 不會被收上岸、journald 重開機就清空。
#
# 免人工輸入密碼(選用,但 --unattended 依賴它):
#   階段 A 有兩種密碼要人在鍵盤前輸入 —— 本機 sudo(A3/A4/A4b/A6/A8)與遠端主機
#   (A9 的 ssh-copy-id)。兩者都可以改由事先放好的密碼檔提供。沒指定路徑時依序找:
#       1) ~/.nssms_deploy_pass          單機覆寫(OTA 碰不到，某一台特有的密碼放這)
#       2) config/deploy_sudo_pass.txt   船隊共用(隨 OTA 散佈，改一次全船隊都有)
#   遠端主機的對應是 ~/.nssms_remote_pass 與 config/deploy_remote_pass.txt。
#   放好就會自動採用。檔案不存在、或密碼都不對時，一律退回原本的人工輸入 —— 這個
#   功能只是省掉打字，不改變任何一步該不該做。
#
#   sudo 密碼檔可以放**多組**密碼,一行一個(空白行略過),腳本會由上往下逐個試到通過
#   為止。船隊各機的帳密並不一致(有的機器有主/次兩組、有的機器帳號與密碼相同),多組
#   候選讓同一份檔案能帶著跑完整批,不必每台改一次:
#       mkdir -p config
#       printf '%s\n' '主要密碼' '次要密碼' '另一台的密碼' > config/deploy_sudo_pass.txt
#       chmod 600 config/deploy_sudo_pass.txt
#   遠端密碼檔只取第一行 —— `sudo -v` 試錯不花成本,ssh-copy-id 試錯則會真的去連遠端,
#   多試幾次可能撞上對方的登入失敗鎖定。
#
#   **config/ 在 git 是 ignored,但會經 OTA 散佈**(CLINK 的 config/ 上傳到 STANDARD,
#   各船下載覆蓋)。所以放在那裡的密碼檔是「改一次、全船隊都有」,同時 git diff 乾淨
#   也不代表沒有東西要發佈。SFTP 是鏡像語意、權限會跟著傳,所以發布端那一份務必是
#   600 —— 存成 664 的話整個船隊都會拿到 664(船上會自動收緊並警告,但該修的是源頭)。
#   **不要把密碼寫死在這支腳本裡**:它在版本控制裡,而且全程 tee 進 deploy/logs/(那個目錄會
#   被 fleet log 收上岸)。密碼檔至少是 ignored 的、也不會被寫進任何一行記錄。
#
# 特性：
#   * venv 安裝全程 --no-index，永不連 PyPI（階段 C 的 SFTP 下載另當別論）。
#   * 優先使用船端 python3.10，沒有時沿用 python3；不安裝 Python runtime。
#   * venv 與系統 site-packages 隔離。
#   * 在任何系統變更前驗證平台、tmux deb 與其 sha256 manifest。
#   * 安裝後在 venv 內驗證關鍵套件可正常匯入。
#   * 全程輸出（stdout + stderr）逐字寫進 deploy/logs/deploy_offline_<時間>.log，與兩支
#     巡檢器的 Markdown 報告放在同一個 deploy/logs/。報告記結果，這一份記過程；船上回報
#     問題寄它。刻意不放專案根目錄的 logs/:那裡是 sftp 傳輸自己的 D_/U_*.csv，混在一起
#     既難找、也讓 scheduler cleanup_rules.json 的規則必須逐一指名檔名才不會誤刪。
#   * tmux 依平台選用 Bionic/Jammy deb；缺 sudo 時安全停止，不使用 rootless 解包。
#   * 密碼(若使用密碼檔)只經由 askpass helper 讀檔交給 sudo / ssh，絕不出現在命令列
#     參數或輸出裡 —— 命令列參數 ps 看得到，而輸出會整份落進 deploy/logs/。
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLATFORMS_ROOT="${SCRIPT_DIR}/platforms"
# wheelhouse / virtualenv_wheels 與 debs 同構：各平台一份，放在自己的 profile 底下，
# manifest 就放在該目錄**裡面**。理由與 debs 相同 —— 校驗的基準目錄是 wheelhouse 自己，
# 混進一份共用 manifest 只會在換平台時對不上。實際路徑在 banner_and_preflight 裡由
# 偵測到的 profile 決定（見 resolve_wheelhouse）；這裡的值只是「還沒偵測」的預設。
WHEELHOUSE="${SCRIPT_DIR}/wheelhouse"
MANIFEST="${SCRIPT_DIR}/MANIFEST.txt"
VENV_WHEELS=""         # 空＝交給 install_virtualenv_offline.sh 自己找同層 virtualenv_wheels/
WHEELHOUSE_LAYOUT=""   # profile / legacy —— 只用於訊息，讓記錄看得出走了哪一條
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
SHARE_DIR="$(dirname "$PROJECT_DIR")"
# 船舶基本資訊檔：供各設定檔的 {vsl_name}/{ipc} 佔位符替換使用（見 settings.py）。
VESSEL_INFO="${SHARE_DIR}/.env/vessel_basic_info.json"

DEFAULT_VENV="${HOME}/venv/wanhai_nssms/share/sftp_transfer"
VENV_DIR="${DEFAULT_VENV}"
PYTHON_BIN=""          # 空字串＝自動偵測（優先 python3.10，其次 python3）
# 預設安裝測試堆疊（pytest 等），讓部署後的 health_check 預設就會實際跑單元測試。
# 以 --skip-tests 關閉：不裝測試套件，且轉傳 --skip-tests 讓 health_check 略過。
INSTALL_TESTS=1
CHECK_ONLY=0
# --unattended:由每日 timer(nssms-deploy-reconcile)呼叫的無人模式。見檔頭「每日自動補裝」。
# UNATTENDED_FAIL 累計「原本會中止整份部署、在無人模式下降級成一筆記錄」的失敗次數，
# 收尾時決定離開碼 —— systemd 看得到的失敗才是岸上看得到的失敗。
UNATTENDED=0
UNATTENDED_FAIL=0
# 需要 root 卻拿不到 sudo 而被擋下的項目數。與 UNATTENDED_FAIL 刻意分開:
# 「做了但失敗」要修的是那支安裝器，「想做但沒授權」要修的是密碼檔 —— 兩種修法完全
# 不同，折成同一個數字等於把唯一能讓岸上動手的線索丟掉。
UNATTENDED_BLOCKED=0
UNATTENDED_SKIP_VENV=0
SKIP_VERIFY=0
RECREATE=0
RUN_HEALTH=1
# 部署完成後是否立即跑一次完整啟動流程(下載程式碼 + 裝環境 + 啟動服務)。
RUN_LAUNCH=1
# 一旦宣告「以下不再需要任何輸入」就設為 1；此後任何提示都是程式錯誤（見 ask_yn）。
NO_MORE_INPUT=0
# tmux 的補齊結果。在 file scope 先給值（比照 MIGRATE_STATUS）：stage_launch_decision
# 與 stage_summary 都會讀它，而 set -u 下讀到未定義變數會直接中止部署。
TMUX_STATUS="未執行"
# 照片同步金鑰的設定結果。同上：stage_summary 會讀它，而該 stage 在非 IPC-2 上會提早
# return —— 雖然它 return 前一定已賦值，仍在 file scope 先給值，理由與 TMUX_STATUS 相同。
SSH_KEY_STATUS="未執行"
# apt 依賴修復的結果。同上:兩份總結都會讀它,而 stage_apt_repair 有好幾個提早 return 的出口。
APT_REPAIR_STATUS="未執行"
# TeamViewer 更新的結果。同上:兩份總結都會讀它,而 stage_teamviewer 有好幾個提早 return 的出口。
TEAMVIEWER_STATUS="未執行"
# 停用 GNOME tracker 的結果。同上:兩份總結都會讀它,stage_gnome_tracker 有好幾個提早 return 的出口。
TRACKER_STATUS="未執行"
# 18.04 IPC-3 舊系統殘留的清除結果。同上。
LEGACY_IPC3_STATUS="未執行"
# IPC-3 一次性舷梯截圖的結果。同上(只有無人模式的總結會讀)。
GANGWAY_STATUS="未執行"
# 靜態 ffmpeg 的安裝結果。同上:兩份總結都會讀它,stage_ffmpeg 有好幾個提早 return 的出口。
FFMPEG_STATUS="未執行"
# booster(sftp_transfer / scheduler)的版本與完整性。同上:兩份總結都會讀它們。
BOOSTER_VERSIONS="未讀取"
BOOSTER_INTEGRITY_STATUS="未執行"

# --- 免人工輸入密碼(見下方「密碼檔」一節)----------------------------------
# 空字串＝沒有指定，會依序找下面兩個預設位置；兩個都不存在時，行為與本功能加入前
# 完全相同(照樣在終端機問)。
SUDO_PASS_FILE="${NSSMS_SUDO_PASS_FILE:-}"
SSH_PASS_FILE="${NSSMS_SSH_PASS_FILE:-}"
# 船隊共用的那一份:config/ 在 git 是 ignored(.gitignore:26)，但**會經 OTA 散佈** ——
# CLINK 的 config/ 會上傳到 STANDARD，再被各船下載覆蓋。所以放在這裡的密碼檔是
# 「改一次、全船隊都有」，這正是它該在的位置(config/ 本來就放明碼密碼的設定檔)。
FLEET_SUDO_PASS_FILE="${PROJECT_DIR}/config/deploy_sudo_pass.txt"
FLEET_SSH_PASS_FILE="${PROJECT_DIR}/config/deploy_remote_pass.txt"
# 單機覆寫:OTA 會覆蓋 config/，所以某一台特有的密碼要放在 OTA 碰不到的地方。
# 這一份先試(見 sudo_auth_setup)——機器自己的設定贏過船隊共用的那份。
LOCAL_SUDO_PASS_FILE="${HOME}/.nssms_deploy_pass"
LOCAL_SSH_PASS_FILE="${HOME}/.nssms_remote_pass"
ASKPASS_DIR=""            # mktemp -d 出來的 0700 目錄；EXIT 時整個刪掉
# 只有 ssh 這一條需要記住 helper 的路徑:它是由 run_ssh_key_installer 在呼叫安裝器時
# 明確傳進去的(見該函式)。sudo 那一條不需要對應的變數 —— 它靠的是 export 出去的
# SUDO_ASKPASS 與同名的 sudo 函式,沒有任何一處要回頭問「當初那支 helper 在哪」。
SSH_ASKPASS_HELPER=""     # 非空＝A9 的 ssh-copy-id 走密碼檔
MADE_ASKPASS=""           # make_askpass 的回傳值(見該函式:不能用命令替換取回)

# --- 顏色輸出 --------------------------------------------------------------
if [ -t 1 ]; then
  R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; B=$'\e[36m'; N=$'\e[0m'
else
  R=""; G=""; Y=""; B=""; N=""
fi
info()  { printf "%s[INFO]%s %s\n"  "$B" "$N" "$*"; }
ok()    { printf "%s[ OK ]%s %s\n"  "$G" "$N" "$*"; }
warn()  { printf "%s[WARN]%s %s\n"  "$Y" "$N" "$*"; }
err()   { printf "%s[FAIL]%s %s\n"  "$R" "$N" "$*" >&2; }

# --- 完整終端記錄（deploy/logs/deploy_offline_<時間>.log）-------------------
# 兩支巡檢器各自會寫 Markdown 報告，但那兩份是「部署完成後的狀態」；部署當下的過程
# ——哪個安裝器 exit 幾、操作者選了 Y 還是 n、pip 卡在哪個 wheel、sudo 有沒有輸入
# ——原本只存在於終端機，關掉視窗就沒了。船上排錯時能寄回岸上的只有檔案，所以這一份
# 逐字記錄跟兩份報告一樣落在 deploy/logs/。
#
# 做法：把 stdout 與 stderr 一起接到 tee，一份原樣進終端機（保留顏色），一份經 sed
# 去掉 ANSI 逃脫碼、再逐行加上時間戳後進檔案（讓 log 能 grep、能貼進工單）。合流
# stderr 是刻意的：err() 寫 stderr，分兩份存會讓「哪一步失敗」失去時間順序。
#
# 兩個已知的取捨：
#   * 子程序（install_*.sh / health_check.py）的 stdout 從此是 pipe 而非 tty，它們的
#     `[ -t 1 ]` / isatty() 會關掉自己的顏色，螢幕上因此變單色。可接受：那些判斷全都
#     只影響顏色，真正會改變行為的分支看的是 `[ -t 0 ]`（stdin），而 stdin 不動 ——
#     所以 ask_yn 的提問與 sudo 密碼輸入都不受影響。本腳本自己的顏色也不受影響：上面
#     那段 `[ -t 1 ]` 在 main() 之前就算完了，那時 fd 1 還是終端機。
#   * 原始 fd 先存進 3/4，離開前由 EXIT trap 還原並等 tee 收工。少了這一步，最後幾行
#     會晚於 shell 提示符才印出來，也可能來不及寫進檔案。
TRANSCRIPT=""            # 記錄檔路徑；空字串＝這次沒留成記錄（stage_summary 會讀）
TRANSCRIPT_TEE_PID=""

# 記錄檔逐行加上時鐘。只加在**檔案**這一路，終端機那一路完全不動（見下方 exec）：
# 螢幕上是即時的，時間對站在機器前的人沒有用；真正需要它的是事後排錯 ——「停在哪一步、
# 停了多久」。原本整份記錄一個時間戳都沒有，於是要回答這個問題只能拿 launcher.log 的
# 起訖行、兩份 Markdown 報告的檔名時間去反推，而那幾個點之間的空白仍然是猜的。
#
# 為什麼是 bash 迴圈而不是 awk 或 moreutils 的 ts：機上的 awk 是 mawk（沒有 strftime），
# ts 也不在離線包裡。printf '%(...)T' 是 bash 4.2 起的內建，零依賴、不多開行程。
#
# 兩個要知道的限制（都不是這一層能修的）：
#   * 時間戳記的是「這一行**抵達**記錄器」的時刻。子程序的 stdout 在這裡是 pipe，所以
#     Python（health_check.py 等）會塊緩衝到 8 KB 才吐一次 —— 那一整批會拿到幾乎相同的
#     時間。要看某一行真正發生的時刻，得讓那支程式自己不緩衝。
#   * pip 那種用 \r 原地更新的進度是同一行，要等它換行才會落檔，時間戳因此是該段的結束
#     時刻而不是開始。終端機顯示不受影響（tee 是逐位元組轉發的）。
#
# read -r 保留反斜線；`|| [ -n "$line" ]` 讓最後一行沒有換行時也不會被丟掉。
stamp_lines() {
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    printf '%(%F %T)T %s\n' -1 "$line"
  done
}

start_transcript() {
  # --unattended 每天跑一次，而 transcript 是「一次一檔、不覆蓋、不自動清理」的形狀 ——
  # 每年就是 365 個孤兒檔，而 cleanup_rules.json 裡沒有任何一條涵蓋 deploy_offline_*.log。
  # 更關鍵的是這個目錄**並不會被收上岸**:岸端的 log_monitor 拉的是 /fleet/.../sftp_logs
  # (各次傳輸自己的 CSV)，不是這裡。所以 transcript 對無人模式既沒有岸端價值、又要付
  # 磁碟代價。無人模式的記錄改由 unit 外層的 lib/unit_log.sh 負責 —— 它自帶每日輪替、
  # 1 MiB 上限與 14 代保留，是這個 repo 對「長期每日產出」既有的答案。
  if [ "$UNATTENDED" -eq 1 ]; then
    return 0
  fi
  local dir="${SCRIPT_DIR}/logs"     # deploy/logs/,與傳輸 CSV 的 logs/ 分開(見檔頭)
  # 測試會真的把這支腳本跑起來(--check-only),而記錄檔預設寫進 deploy/logs/ ——
  # 那個目錄會被 fleet log 收走上傳。WH102-2 就出現過這個形狀:船上的 logs/ 躺著一份
  # 平台寫著 ubuntu-18.04 的部署記錄,實際上是 tests/test_offline_deploy.py 用
  # NSSMS_TEST_OVERRIDES 假造 Bionic 跑出來的產物 —— 但操作者讀到的是「這台 Jammy 被
  # 認成 Bionic 了」。偵測 override 只有測試會開(offline_common.sh 在非測試模式直接
  # 拒絕它),所以用它來把記錄改寫到暫存目錄,不必每支新測試都記得改設定。
  if [ "${NSSMS_TEST_OVERRIDES:-0}" = "1" ]; then
    dir="${TMPDIR:-/tmp}/nssms-deploy-transcripts"
  fi
  local path
  path="${dir}/deploy_offline_$(date '+%Y%m%d_%H%M%S').log"
  # 寫不進去不是中止部署的理由（唯讀掛載、權限不對都可能）——少一份記錄而已。
  # 兩處的 2>/dev/null 都寫在失敗的重導向**之前**：重導向錯誤是由 shell 自己印的，
  # 寫在後面就來不及擋（`: >>path 2>/dev/null` 會漏出一行 Permission denied）。
  if ! mkdir -p "$dir" 2>/dev/null || ! : 2>/dev/null >>"$path"; then
    warn "無法寫入 ${dir}，本次不留完整終端記錄。"
    return 0
  fi
  TRANSCRIPT="$path"
  exec 3>&1 4>&2
  exec > >(tee >(sed -u 's/\x1b\[[0-9;?]*[a-zA-Z]//g' | stamp_lines >>"$TRANSCRIPT")) 2>&1
  # $! 取到的是最外層那支 tee（stamp_lines 在內層程序替換裡，不影響這個值）。tee 收工
  # 時內層才會看到 EOF，所以等它就等於等整條鏈 —— 這也是下面只 wait 一個 PID 的理由。
  TRANSCRIPT_TEE_PID=$!   # bash >= 5.1 會把程序替換的 PID 放進 $!；舊版取不到就少了等待
  trap on_exit EXIT
}

# EXIT 要收的兩件事。askpass helper 先刪:它是密碼檔的替身,任何離開路徑(set -e 中止、
# Ctrl-C、正常結束)都不該把它留在 /tmp。刪完才還原 fd 與等 tee —— 反過來的話,還原
# fd 那一步若卡住,helper 就留下了。
#
# 這道 trap 由 start_transcript 與 sudo_auth_setup 各設一次(同一個 handler,重設無害):
# 記錄檔開不起來時 start_transcript 會提早 return,那條路徑上仍然要有人負責刪 helper。
# shellcheck disable=SC2317  # 由 trap ... EXIT 呼叫,shellcheck 看不到那條路徑
on_exit() { askpass_cleanup; stop_transcript; }

# shellcheck disable=SC2317  # 由上面的 trap ... EXIT 呼叫,shellcheck 看不到那條路徑
stop_transcript() {
  [ -n "$TRANSCRIPT_TEE_PID" ] || return 0
  exec 1>&3 2>&4          # 先放掉寫入端，tee 才看得到 EOF
  wait "$TRANSCRIPT_TEE_PID" 2>/dev/null || true
  TRANSCRIPT_TEE_PID=""
}

# --help 只印檔頭那一段（第 2 行到第一個非註解行為止）。原本是 grep '^#' "$0"，
# 會把全檔 170 多行 column-0 實作註解一起倒出來 —— 這支腳本的實作註解特別多、特別長，
# 於是 --help 反而是最難讀的那份說明。
usage() { awk 'NR == 1 { next } !/^#/ { exit } { sub(/^# ?/, ""); print }' "$0"; exit 0; }

# --- 小工具 ----------------------------------------------------------------
# 執行一支指令並把離開碼留在全域 RC，不中斷腳本。原本每一處都寫成
#     set +e; cmd; RC=$?; set -e
# 三行一組，共 17 組。其實 errexit 對 `cmd || RC=$?` 的左側本來就豁免，不需要關掉它
# —— 關掉反而危險：那三行之間日後被插進新指令時，那些指令會無聲失去 errexit 保護。
RC=0
run_rc() { RC=0; "$@" || RC=$?; }

# wheelhouse 裡有沒有這個套件的輪子。wheel 檔名的 name 欄位用底線與大小寫變體,
# 比對前一起正規化(PEP 503)。
wheelhouse_has() {  # $1 = 套件名, $2 = wheelhouse 目錄
  local norm; norm="$(printf '%s' "$1" | tr 'A-Z_.' 'a-z--')"
  find "$2" -maxdepth 1 -name '*.whl' -printf '%f\n' 2>/dev/null \
    | sed 's/-.*//' | tr 'A-Z_.' 'a-z--' | grep -qx "$norm"
}

# 是非題。提示文字（含 "[Y/n]" / "[y/N]"）由呼叫點自帶：它同時是給操作者看的說明**和**
# 預設值的宣告，分開寫必然會有一天不一致。$2 是「直接按 Enter」與非互動時採用的預設。
#
# 原本 11 處各自手寫 read + case：`""|Y|y)` 是預設同意、`Y|y)` 是預設拒絕，兩者只差
# 三個字元，而其中兩處的預設值管的是「會不會讓一台正在接管的船失去接管」——
# 26ebe1a 修的就是那兩處被寫錯的預設值。收成一處後，預設值變成呼叫點上讀得出來的參數。
ask_yn() {  # $1=提示（須含 [Y/n] 或 [y/N]） $2=預設 Y|N → rc 0=同意
  local ans=""
  if [ "$NO_MORE_INPUT" -eq 1 ]; then
    # 守住「所有需要輸入的東西都集中在最前面」。venv 建置是一長段無人干預的流程，若它
    # 之後還冒出提示，操作者就得守在機器前等它跑完才能回答 —— 那是這支腳本最實際的體驗
    # 問題。寧可在開發時當場中止，也不要在船上讓人乾等。
    err "內部錯誤：宣告「不再需要輸入」之後仍出現提示：$1"
    exit 1
  fi
  if [ -t 0 ]; then
    read -r -p "$1" ans || ans=""
  fi
  [ -n "$ans" ] || ans="$2"
  # 把實際採用的答案印出來，否則終端記錄裡會是一串沒有答案的問題：提示本身走 stderr、
  # 已隨 2>&1 進 log，但操作者敲的字只由終端機回顯，不經 fd 1/2。非互動時這一行也
  # 順便說明採用了哪個預設。
  printf "       （採用：%s）\n" "$ans"
  case "$ans" in Y|y) return 0 ;; *) return 1 ;; esac
}

# --check-only 的承諾是「只驗證，不安裝」。把它做成一道實際的閘門，而不是靠每一段各自
# 記得寫 if：任何會改變機器狀態的動作（寫身分檔、刪檔、佈署 unit、sudoers、usermod、
# 建 venv）都先過這裡。26ebe1a 是「漏掉守衛，--check-only 一路把身分檔與 systemd 都改掉」
# 的事故修復，而 fd4f8db 新增 docker 群組時又得手工複製一次守衛 —— 下一個新增步驟若
# 忘了寫，這道閘門會讓它當場中止，而不是靜默造成變更。
mutating() {  # $1... = 動作說明
  if [ "$CHECK_ONLY" -eq 1 ]; then
    err "內部錯誤：--check-only 下不該執行變更動作：$*"
    exit 1
  fi
}

# --- 「需要密碼的步驟做不做得成」-------------------------------------------
# 階段 A 有 8 處原本寫成 `[ ! -t 0 ] → 略過`。那些閘門真正想表達的條件不是「有沒有
# 終端機」，而是**「能不能在沒有人的情況下取得 sudo」** —— 每一處的原註解都寫著理由是
# 「無法輸入 sudo 密碼」。密碼檔機制出現之後，這兩件事不再等價：systemd user session
# 沒有 tty，但 askpass 照樣拿得到 sudo。
#
# 沒有密碼檔時這個函式退回 `[ -t 0 ]`，所有行為與密碼檔功能加入前**完全相同**。
sudo_obtainable() {
  if [ -t 0 ] || [ -n "${SUDO_ASKPASS:-}" ]; then return 0; fi
  # 記在這裡而不是每個呼叫點:漏記一處就等於那一項被靜默略過，而「靜默」正是這整件事
  # 要根治的毛病。每個 stage 只會評估一次這個條件，所以不會重複計數。
  [ "$UNATTENDED" -eq 1 ] && UNATTENDED_BLOCKED=$((UNATTENDED_BLOCKED + 1))
  return 1
}

# 遠端主機密碼(只有 A9 的 ssh-copy-id 要)。與上面刻意分開:兩者是不同的祕密，
# 有本機 sudo 不代表有遠端主機的密碼。
ssh_pass_obtainable() { [ -t 0 ] || [ -n "$SSH_ASKPASS_HELPER" ]; }

# 在 --unattended 下把「原本會中止整份部署」的失敗降級成一筆記錄。
#   rc 0 = 已記錄，呼叫端應該 return（跳過這一項，繼續巡下一項）
#   rc 1 = 不是無人模式，呼叫端照原本的 exit
# 為什麼要降級:每日排程因為某一項裝不起來就整支中止，等於後面所有項目都跟著停擺，
# 而那些項目多半與失敗的那一項無關。失敗本身不會被吞掉 —— 它進 UNATTENDED_FAIL，
# 最後反映在離開碼上，systemd 會把整個 unit 標成 failed（automation_health_check 的
# check_failed_units 會看到）。
unattended_note_fail() {  # $1=一句話說明
  [ "$UNATTENDED" -eq 1 ] || return 1
  UNATTENDED_FAIL=$((UNATTENDED_FAIL + 1))
  warn "--unattended：記錄失敗並繼續 —— $1"
  return 0
}

# --- 密碼檔:免人工輸入 sudo 與遠端主機密碼 --------------------------------
# 這支腳本原本有兩種密碼要人在鍵盤前輸入，性質完全不同:
#   1) 本機 sudo    —— clink 遷移 / gpio / docker 群組 / polkit / GDM / sudoers / tmux
#   2) 遠端主機密碼 —— 只有 A9 的 ssh-copy-id(照片同步金鑰，僅實體 IPC-2)
# 兩者都可以改由事先放好的密碼檔提供，讓整段階段 A 不必有人守在鍵盤前一題一題打。
#
# 為什麼是密碼檔而不是寫死在這支腳本裡:這支腳本在版本控制裡，而且全程 tee 進 deploy/logs/
# (那個目錄會被 fleet log 收上岸)。寫死等於把密碼寫進 commit 歷史與每一份部署記錄，
# 而那兩個地方都刪不乾淨。密碼檔則是 ignored 的、也從不出現在任何一行輸出裡。
#
# 密碼檔本身仍然會散佈:預設位置之一的 config/ 雖然 git ignored，卻是隨 OTA 傳到全船
# 隊的(那正是它被選為預設位置的理由 —— 改一次全船隊都有)。所以它的內容要當成「整個
# 船隊共用的祕密」看待，單台機器特有的密碼請改放 $HOME 那一份，OTA 不會覆蓋它。
#
# 沒有密碼檔時一切行為與本功能加入前完全相同(照樣在終端機問)——這是刻意的:船上多數
# 機器仍是一台一台人工部署，密碼檔是給「同一批機器要連續部署很多台」的場合用的。

# 密碼檔能不能用。刻意嚴格:權限不對就拒用、退回人工輸入，而不是將就 —— 一個 0644 的
# 密碼檔比「要多打一次密碼」危險得多，而這裡是唯一會發現它的時機。
passfile_usable() {  # $1=路徑 $2=用途(訊息用) → rc 0=可用
  local f="$1" what="$2" mode=""
  [ -n "$f" ] || return 1
  if [ ! -f "$f" ]; then
    warn "找不到${what}密碼檔:$f(改為人工輸入)"
    return 1
  fi
  if [ ! -O "$f" ]; then
    warn "${what}密碼檔不屬於 $(id -un):$f(改為人工輸入)"
    return 1
  fi
  mode="$(stat -c '%a' -- "$f" 2>/dev/null || true)"
  # *00 ＝ 群組與其他人都沒有任何權限(600 / 400 / 700 都算)。
  #
  # 權限過寬時自動收緊，而不是拒用。理由是 OTA:SFTP 的上下載是鏡像語意，會把權限
  # 一起帶過去(uploader 的 sftp.chmod / downloader 的 os.chmod)——所以發布端若不小心
  # 存成 664，整個船隊會一起拿到 664 的密碼檔。與其讓每一台各自失敗，不如每一台各自
  # 修好並說一聲;真正該修的是發布端那一份，訊息也這麼寫。
  # 讀不到權限時一律拒用:寧可多打一次密碼，也不要在看不見的狀態下用它。
  case "$mode" in
    *00) ;;
    "")  warn "無法判讀${what}密碼檔的權限:$f(改為人工輸入)"; return 1 ;;
    *)   warn "${what}密碼檔權限過寬($mode):$f"
         if [ "$CHECK_ONLY" -eq 1 ]; then
           # --check-only 不改機器上的任何東西，連這個也不例外(見 mutating)。
           warn "--check-only 不動它;正式部署時會自動收緊為 600。"
         elif chmod 600 -- "$f" 2>/dev/null; then
           ok "已把${what}密碼檔收緊為 600:$f"
           warn "發布端(CLINK)那一份也要 chmod 600，否則下次 OTA 會再把 $mode 傳回來。"
         else
           warn "收緊權限失敗，改為人工輸入。請手動執行:chmod 600 $f"
           return 1
         fi ;;
  esac
  # 空檔等於沒有密碼。用管線判斷而不是 $(cat)，密碼才不會被放進任何一個變數 ——
  # 變數會在 set -x 或往後某個 echo 裡漏出來。
  if ! grep -q '[^[:space:]]' -- "$f"; then
    warn "${what}密碼檔是空的:$f(改為人工輸入)"
    return 1
  fi
  # 放在版本控制的目錄裡遲早會被 commit 上去。config/ 是唯一的例外:它整個目錄都在
  # .gitignore 裡，而且本來就是放明碼密碼設定檔的地方。其餘位置一律警告(不擋 ——
  # 那是操作者的機器、他的決定)。
  case "$(readlink -m -- "$f")" in
    "$PROJECT_DIR"/config/*) ;;
    "$SHARE_DIR"/*)
      warn "${what}密碼檔放在版本控制的目錄底下:$f"
      warn "建議移到 $FLEET_SUDO_PASS_FILE(隨 OTA 散佈)或 \$HOME，避免被 commit。"
      ;;
  esac
  return 0
}

# 密碼檔裡有幾個候選密碼(一行一個，空白行不算)。
# 為什麼要多個候選:同一批船機的帳密並不一致 —— 有的機器有主/次兩組密碼，有的機器
# 帳號與密碼相同。一台一台改檔案等於沒有省到事，所以改成「把船隊會用到的幾組都寫進
# 同一份檔案，由腳本逐個試」，一份檔案就能帶著跑完整批。
passfile_count() {  # $1=路徑
  # grep -c 在「一行都沒有」時會印 0 **並且** 回非零，所以 `|| printf 0` 會印出兩個 0。
  # 接住它但不補印，空字串再由下面那行補成 0 —— 呼叫端拿到的一定是個數字(它要拿去做
  # 算術比較，空字串會讓 set -e 下的 [ ] 直接中止部署)。
  local n; n="$(grep -c '[^[:space:]]' -- "$1" 2>/dev/null || true)"
  printf '%s\n' "${n:-0}"
}

# 產生一支 askpass helper。它只做一件事:把密碼檔的第 N 個非空白行印出來。密碼本身
# 不寫進 helper，helper 裡只有密碼檔的路徑 —— sudo/ssh 真的需要密碼時才去讀那個檔，
# 所以密碼在檔案系統上仍然只有一份、只有一個權限要顧。
# 順手去掉結尾的 CR:在 Windows 上編輯過的密碼檔會多一個，而那是最難查的一種「密碼
# 明明是對的卻一直失敗」。
#
# 結果放進 MADE_ASKPASS 而不是印到 stdout:`h=$(make_askpass ...)` 會讓整個函式跑在
# 子 shell 裡，於是它對 ASKPASS_DIR 的賦值不會回到這裡 —— 每呼叫一次就多一個 mktemp
# 目錄，而 askpass_cleanup 只認得最後(其實是一個都不認得)那一個，helper 就留在 /tmp 了。
make_askpass() {  # $1=密碼檔路徑 $2=helper 檔名 $3=第幾個候選(預設 1) → 結果放進 MADE_ASKPASS
  if [ -z "$ASKPASS_DIR" ]; then
    ASKPASS_DIR="$(mktemp -d "${TMPDIR:-/tmp}/nssms-askpass.XXXXXX")"
    chmod 700 "$ASKPASS_DIR"
  fi
  local helper="${ASKPASS_DIR}/$2" nth="${3:-1}"
  # helper 的內容全部是字面值，只有密碼檔路徑與候選序號靠 printf 帶進去(%q 轉義，
  # 路徑含空白也不會壞)。密碼本身從不進入 helper，需要時才由它去讀那個檔。
  {
    printf '%s\n' '#!/usr/bin/env bash'
    printf '%s\n' '# 由 deploy_offline.sh 產生；該腳本離開時連同上層目錄一起刪除。'
    printf '%s\n' '# 印出密碼檔的第 N 個非空白行(去掉結尾的 CR，讓 Windows 上編過的檔也能用)。'
    printf 'grep %q -- %q | sed -n %qp | tr -d %q\n' '[^[:space:]]' "$1" "$nth" '\r\n'
  } >"$helper"
  chmod 700 "$helper"
  MADE_ASKPASS="$helper"
}

# shellcheck disable=SC2317  # 由 trap ... EXIT 呼叫,shellcheck 看不到那條路徑
askpass_cleanup() {
  [ -n "$ASKPASS_DIR" ] || return 0
  rm -rf -- "$ASKPASS_DIR"
  ASKPASS_DIR=""
}

# 預先取得 sudo 憑證。這是整個機制的關鍵:腳本裡每一處需要 root 的地方，判斷方式都是
# `sudo -n true`(本檔與 install_tmux_offline.sh 皆然)—— 憑證一旦快取住，它們全部自動
# 通過，一個呼叫點都不必改。
#
# 但 sudo 的 timestamp 預設只有 15 分鐘，而階段 A 中間夾著好幾題 [Y/n]，操作者慢一點
# 就會超時。所以除了預先快取，成功時還會定義一個同名的 sudo 函式自動補上 -A(沒有
# SUDO_ASKPASS 時 `sudo -A` 會直接失敗，所以這個函式只在成功時才定義)——超時後的那次
# sudo 會再問一次 askpass，而不是回頭問終端機。export -f 讓子安裝器也吃得到同一套:
# install_tmux_offline.sh / install_udisks_mount_policy.sh / install_gdm_autologin.sh
# 都是 bash，而它們自己也會呼叫 sudo。
#
# 【--check-only 也會跑這一段】`sudo -v` 不改變機器上的任何東西(只動 sudo 自己的
# timestamp)，而「密碼檔到底能不能用」正是 --check-only 該回答的問題之一 —— 帶著
# 隨身碟去部署一整批之前，先在一台上用 --check-only 驗一次比什麼都值得。
sudo_auth_setup() {
  trap on_exit EXIT        # 記錄檔開不起來時 start_transcript 沒設成，這裡補一次
  local files=() f total helper n

  # 明確指定(參數或環境變數)就只用那一個:路徑打錯要當場看得見，不該安靜地改用別份。
  # 沒指定時找兩個預設位置，單機覆寫排在船隊共用之前 —— 某一台有自己的密碼時，先試
  # 對的那一組，不必先讓船隊共用那份白試一輪(每一次失敗都是遠端 auth log 上的一筆)。
  if [ -n "$SUDO_PASS_FILE" ]; then
    files=("$SUDO_PASS_FILE")
  else
    # 預設位置都不存在是常態(多數機器仍是一台一台人工部署)，不值得印一行警告。
    if [ -e "$LOCAL_SUDO_PASS_FILE" ]; then files+=("$LOCAL_SUDO_PASS_FILE"); fi
    if [ -e "$FLEET_SUDO_PASS_FILE" ]; then files+=("$FLEET_SUDO_PASS_FILE"); fi
  fi
  SUDO_PASS_FILE=""
  [ "${#files[@]}" -gt 0 ] || return 0

  for f in "${files[@]}"; do
    passfile_usable "$f" "本機 sudo " || continue
    total="$(passfile_count "$f")"
    info "本機 sudo 密碼改由密碼檔提供:$f(${total} 組候選)"
    n=1
    while [ "$n" -le "$total" ]; do
      make_askpass "$f" sudo-askpass.sh "$n"
      helper="$MADE_ASKPASS"
      export SUDO_ASKPASS="$helper"
      # 這裡是**兩次**呼叫，不是一次寫錯:它們做的是兩件不同的事。
      #
      # 第一次帶 -k 是「試這一組對不對」。-k 讓 sudo 忽略既有快取，否則前一次 sudo 留
      # 下的 timestamp 會讓任何一組密碼都「看起來成功」—— 密碼檔寫錯就要到 15 分鐘後
      # 的某個 stage 中間才爆開，而那時 systemd 已經改了一半。逐組試也靠它:沒有 -k，
      # 第二組會直接吃到第一組的快取。
      #
      # 第二次不帶 -k 是「把憑證真的存起來」。man sudo:-k 與其他選項併用時,sudo 會
      # 忽略快取**而且不更新 timestamp** —— 所以只跑第一次的話,密碼驗過了卻沒有留下
      # 任何憑證,後面每一處 `sudo -n true` 仍然會失敗(install_tmux_offline.sh:196、
      # 本檔的 GDM/sudoers 探測都靠它判斷有沒有 root)。這個 bug 只有實跑才抓得到:
      # 第一次呼叫的離開碼是 0,看起來一切正常。
      #
      # 2>/dev/null 蓋掉 sudo 的 "Sorry, try again" —— 試錯是預期行為，不是故障。
      if command sudo -k -A -v 2>/dev/null; then
        command sudo -A -v 2>/dev/null || true   # 建立 timestamp(見上)
        ok "sudo 憑證已預先取得(第 ${n} 組密碼)，階段 A 不會再問本機密碼。"
        SUDO_PASS_FILE="$f"
        # 定義在函式內，但 bash 的函式定義一律是全域的 —— 於是「只有成功時才有這個函式」
        # 這件事得以成立(沒有 SUDO_ASKPASS 時 `sudo -A` 會直接失敗，不能無條件定義)。
        # shellcheck disable=SC2317
        sudo() { command sudo -A "$@"; }
        export -f sudo
        return 0
      fi
      n=$((n + 1))
    done
    warn "$f 的 ${total} 組密碼都不適用於本機。"
  done
  # 全部落空。這裡刻意不中止部署:密碼檔只是省打字，不是必要條件。
  warn "沒有可用的 sudo 密碼 —— 改為人工輸入。"
  warn "(本機帳號是 $(id -un);船隊共用那份請確認含有它那一組，或改放 $LOCAL_SUDO_PASS_FILE。)"
  unset SUDO_ASKPASS
  command sudo -k 2>/dev/null || true   # 別把失敗的試錯狀態留給後面的 sudo -n 探測
}

# 遠端主機密碼(只給 A9 的 ssh-copy-id)。這裡只準備 helper，真正用它的是
# run_ssh_key_installer —— 因為多數機器(非實體 IPC-2)根本走不到那一步。
ssh_auth_setup() {
  local files=() f
  if [ -n "$SSH_PASS_FILE" ]; then
    files=("$SSH_PASS_FILE")
  else
    if [ -e "$LOCAL_SSH_PASS_FILE" ]; then files+=("$LOCAL_SSH_PASS_FILE"); fi
    if [ -e "$FLEET_SSH_PASS_FILE" ]; then files+=("$FLEET_SSH_PASS_FILE"); fi
  fi
  SSH_PASS_FILE=""
  [ "${#files[@]}" -gt 0 ] || return 0

  for f in "${files[@]}"; do
    passfile_usable "$f" "遠端主機" || continue
    # 遠端這邊只取第一組，也只用第一個可用的檔。sudo 那邊可以逐個試是因為 `sudo -v`
    # 便宜又沒有副作用;ssh-copy-id 試錯則會真的去連遠端主機，多試幾次可能撞上對方的
    # 登入失敗鎖定 —— 而那會連帶讓照片同步整個停擺，代價遠大於省下的一次輸入。
    make_askpass "$f" ssh-askpass.sh 1
    SSH_ASKPASS_HELPER="$MADE_ASKPASS"
    SSH_PASS_FILE="$f"
    info "遠端主機密碼改由密碼檔提供:$f(取第 1 組)"
    return 0
  done
}

# 階段 A 結束時收掉。兩個理由:
#   * 階段 C 會把服務拉起來(reboot_launcher → tmux session)，那些行程會活很久 ——
#     不該讓它們繼承一個指向暫存 helper 的 SUDO_ASKPASS，或一個被 export 的 sudo 函式。
#   * helper 留著沒有用處:階段 A 之後不再有需要密碼的步驟(只剩 `sudo -n` 的唯讀探測)。
# 憑證的 timestamp 不在這裡作廢 —— 那是 sudo 自己的 15 分鐘，行為與人工輸入時一致。
sudo_auth_teardown() {
  unset -f sudo 2>/dev/null || true
  unset SUDO_ASKPASS
  SSH_ASKPASS_HELPER=""
  askpass_cleanup
}

# --- 解析參數 --------------------------------------------------------------
parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --with-tests)  INSTALL_TESTS=1 ;;
      --skip-tests)  INSTALL_TESTS=0 ;;
      --check-only)  CHECK_ONLY=1 ;;
      --unattended)  UNATTENDED=1; RUN_LAUNCH=0 ;;
      --skip-verify) SKIP_VERIFY=1 ;;
      --recreate)    RECREATE=1 ;;
      --no-health-check) RUN_HEALTH=0 ;;
      --no-launch)   RUN_LAUNCH=0 ;;
      --venv)        VENV_DIR="${2:?--venv 需要一個路徑參數}"; shift ;;
      --python)      PYTHON_BIN="${2:?--python 需要一個路徑參數}"; shift ;;
      --sudo-pass-file) SUDO_PASS_FILE="${2:?--sudo-pass-file 需要一個路徑參數}"; shift ;;
      --ssh-pass-file)  SSH_PASS_FILE="${2:?--ssh-pass-file 需要一個路徑參數}"; shift ;;
      -h|--help)     usage ;;
      *) err "未知參數：$1"; echo "執行 --help 查看用法" >&2; exit 2 ;;
    esac
    shift
  done

  # --unattended 與 --check-only 是相反的承諾(一個要改機器、一個保證不改)。同時給等於
  # 沒有說清楚要哪一個,拒絕比猜好。
  if [ "$UNATTENDED" -eq 1 ] && [ "$CHECK_ONLY" -eq 1 ]; then
    err "--unattended 與 --check-only 不能同時使用（前者要補裝，後者保證不改機器）。"
    exit 2
  fi

  if [ -z "$PYTHON_BIN" ]; then
    # 固定系統路徑優先，避免操作者從已啟用的 venv 內執行時，PATH 的 python3
    # 污染 bootstrap，造成 pip --user 在 venv 內被拒絕。
    if [ -x /usr/bin/python3.10 ]; then
      PYTHON_BIN="/usr/bin/python3.10"
    elif [ -x /usr/bin/python3 ]; then
      PYTHON_BIN="/usr/bin/python3"
    elif command -v python3.10 >/dev/null 2>&1; then
      PYTHON_BIN="$(command -v python3.10)"
    else
      PYTHON_BIN="$(command -v python3 2>/dev/null || true)"
    fi
  elif command -v "$PYTHON_BIN" >/dev/null 2>&1; then
    PYTHON_BIN="$(command -v "$PYTHON_BIN")"
  fi

  case "$VENV_DIR" in
    /*) ;;
    *) err "--venv 必須使用絕對路徑：$VENV_DIR"; exit 2 ;;
  esac
  VENV_DIR="$(readlink -m -- "$VENV_DIR")"
  case "$VENV_DIR" in
    /|/bin|/boot|/dev|/etc|/home|/lib|/lib64|/opt|/proc|/root|/run|/sbin|/srv|/sys|/tmp|/usr|/var|\
    "$HOME"|"$PROJECT_DIR"|"$SHARE_DIR")
      err "拒絕把重要目錄當成 venv：$VENV_DIR"
      exit 2
      ;;
  esac
}

# 依偵測到的 profile 決定 wheelhouse / virtualenv_wheels 的實際位置。
# 必須在 nssms_detect_profile 之後呼叫（它要 $PROFILE_DIR）。
#
# 兩種佈局：
#   profile — deploy/platforms/<profile>/wheelhouse/{*.whl,MANIFEST.txt}   ← 正規
#   legacy  — deploy/wheelhouse/ + deploy/MANIFEST.txt                     ← 過渡
#
# legacy 留著是因為已經派送到船上的舊離線包就是那個形狀，換版不該讓它們一次全部失效。
# 但 legacy 只有**單一**一份，換平台必然對不上 —— 所以走 legacy 時會 warn，並且
# 相容性檢查照跑（那才是真正的守門，不是靠目錄名字）。
resolve_wheelhouse() {
  local prof_wh="${PROFILE_DIR}/wheelhouse"
  local prof_vw="${PROFILE_DIR}/virtualenv_wheels"

  if [ -d "$prof_wh" ]; then
    WHEELHOUSE="$prof_wh"
    MANIFEST="${prof_wh}/MANIFEST.txt"
    WHEELHOUSE_LAYOUT="profile：${NSSMS_PROFILE_ID}"
  else
    WHEELHOUSE="${SCRIPT_DIR}/wheelhouse"
    MANIFEST="${SCRIPT_DIR}/MANIFEST.txt"
    WHEELHOUSE_LAYOUT="legacy 共用目錄"
    warn "找不到 ${prof_wh}，退回共用的 deploy/wheelhouse/。"
    warn "共用目錄只有一份，換平台一定對不上；請盡快改成 per-profile 佈局。"
  fi

  # virtualenv 的 bootstrap 輪子同理，但它可以共用：目前那一組全部宣告
  # Requires-Python >=3.6，Bionic 與 Jammy 都吃得下。若哪天要為某個 profile 另備一份，
  # 放 platforms/<profile>/virtualenv_wheels/ 就會自動被挑走。
  if [ -d "$prof_vw" ]; then
    VENV_WHEELS="$prof_vw"
  elif [ -d "${SCRIPT_DIR}/virtualenv_wheels" ]; then
    VENV_WHEELS="${SCRIPT_DIR}/virtualenv_wheels"
  else
    VENV_WHEELS=""
  fi
}

# --- booster 版本(sftp_transfer / scheduler)--------------------------------
# 部署記錄原本沒有寫「這次是用哪一版的 sftp_transfer / scheduler 部署的」,事後追問題只能
# 猜。兩個來源都印:
#   VERSION.json        宣告的版號(人工編輯、納入 git)
#   VERSION.stamp.json  發佈端上傳前產生的事實:版號 + commit + 產生時間(見 version_stamp.py)
# 兩者版號不同代表鏡像更新到一半(stamp 已是新版、其他檔還沒抓完,或反過來)—— 那正是下面
# stage_booster_integrity 會看到「不一致」的時段,先在這裡講出來。
#
# 【刻意用 grep 而不是 python】這一段要在 preflight 驗 Python 之前、任何 exit 之前印出來
# (preflight 失敗與 --check-only 的記錄最需要它),也不能依賴任何可能已經壞掉的 .py。
# 頂層的 "version" 一定是第一個(version_stamp.write_stamp 的鍵順序),而 notes 裡的引號
# 在 JSON 裡是 \" —— `"version"\s*:` 不會誤中。
booster_version_of() {  # $1=根目錄 → 印出一行說明
  local root="$1" declared stamp_ver stamp_commit stamp_built
  declared="$(grep -oP '"version"\s*:\s*"\K[^"]+' "$root/VERSION.json" 2>/dev/null | head -1 || true)"
  if [ ! -d "$root" ]; then
    echo "（目錄不存在）"; return
  fi
  if [ -f "$root/VERSION.stamp.json" ]; then
    stamp_ver="$(grep -oP '"version"\s*:\s*"\K[^"]+' "$root/VERSION.stamp.json" 2>/dev/null | head -1 || true)"
    stamp_commit="$(grep -oP '"commit"\s*:\s*"\K[^"]+' "$root/VERSION.stamp.json" 2>/dev/null | head -1 || true)"
    stamp_built="$(grep -oP '"build_time"\s*:\s*"\K[^"]+' "$root/VERSION.stamp.json" 2>/dev/null | head -1 || true)"
    echo "${declared:-?}（stamp ${stamp_ver:-?} @ ${stamp_commit:-?}，產生於 ${stamp_built:-?}）"
  else
    echo "${declared:-?}（沒有 VERSION.stamp.json）"
  fi
}

log_booster_versions() {
  local name root line declared stamp_ver sep=""
  BOOSTER_VERSIONS=""
  for name in sftp_transfer scheduler; do
    if [ "$name" = "sftp_transfer" ]; then root="$PROJECT_DIR"; else root="$SHARE_DIR/scheduler"; fi
    line="$(booster_version_of "$root")"
    info "$(printf '%-14s: %s' "$name" "$line")"
    # 總結只放宣告的版號(括號前那一段);完整的 stamp 資訊在開頭這兩行。
    BOOSTER_VERSIONS="${BOOSTER_VERSIONS}${sep}${name} ${line%%（*}"
    sep="、"
    declared="$(grep -oP '"version"\s*:\s*"\K[^"]+' "$root/VERSION.json" 2>/dev/null | head -1 || true)"
    stamp_ver="$(grep -oP '"version"\s*:\s*"\K[^"]+' "$root/VERSION.stamp.json" 2>/dev/null | head -1 || true)"
    if [ -n "$declared" ] && [ -n "$stamp_ver" ] && [ "$declared" != "$stamp_ver" ]; then
      warn "$name 的 VERSION.json($declared)與 stamp($stamp_ver)版號不同 —— 鏡像可能更新到一半。"
    fi
  done
}

banner_and_preflight() {
  local preflight_failures=0
  local preflight_rc=4
  echo "==========================================================="
  echo " sftp_transfer 離線部署 (offline deploy — 專屬 venv)"
  echo "==========================================================="
  # 開頭就報路徑（不只在總結）：--check-only 與各種 err + exit 1 都到不了 stage_summary，
  # 而那些正是最需要「記錄在哪」的情況。這一行本身也會進記錄，等於檔案自帶檔名。
  [ -n "$TRANSCRIPT" ] && info "完整終端記錄：$TRANSCRIPT"
  # 用哪一版的 sftp_transfer / scheduler 部署 —— 排在任何 exit(含平台偵測)之前,見該函式。
  log_booster_versions

  # --- 嚴格前置檢查：本函式完成前不得有任何持久變更 -------------------------
  # shellcheck source=deploy/lib/offline_common.sh
  . "${SCRIPT_DIR}/lib/offline_common.sh"
  nssms_detect_profile "$PLATFORMS_ROOT" || exit $?
  PROFILE_DIR="$NSSMS_PROFILE_DIR"
  export NSSMS_PROFILE_ID NSSMS_PROFILE_DIR
  info "平台 profile  : $NSSMS_PROFILE_ID"
  info "系統版本      : $NSSMS_OS_ID $NSSMS_OS_VERSION / $NSSMS_ARCH"
  info "glibc          : $NSSMS_GLIBC"
  if ! command -v "$PYTHON_BIN" >/dev/null 2>&1; then
    err "找不到船端預安裝的 Python：$PYTHON_BIN"
    preflight_failures=$((preflight_failures + 1))
  else
    if ! "$PYTHON_BIN" -c 'import sys; raise SystemExit(0 if getattr(sys, "base_prefix", sys.prefix) == sys.prefix and not hasattr(sys, "real_prefix") else 1)' >/dev/null 2>&1; then
      err "基底直譯器位於虛擬環境中：$PYTHON_BIN"
      err "請以 --python /usr/bin/python3 指定系統直譯器；尚未做任何持久變更。"
      preflight_failures=$((preflight_failures + 1))
    fi
    PY_VER="$("$PYTHON_BIN" -c 'import sys;print(".".join(map(str,sys.version_info[:3])))')"
    PY_TAG="$("$PYTHON_BIN" -c 'import sys;print("cp%d%d"%sys.version_info[:2])')"
    info "基底直譯器    : $PYTHON_BIN ($PY_VER, $PY_TAG；船端預安裝)"
  fi
  resolve_wheelhouse
  info "Wheelhouse    : $WHEELHOUSE（$WHEELHOUSE_LAYOUT）"
  info "專案目錄      : $PROJECT_DIR"
  info "專屬 venv     : $VENV_DIR"
  info "船舶資訊檔    : $VESSEL_INFO"

  # --- wheelhouse 與「這個」直譯器是否真的相容 ------------------------------
  # 這一項刻意放在階段 A 之前。它擋的是「preflight 全綠、階段 B 才發現輪子根本
  # 裝不上」——那個時序下 systemd/sudoers/tmux 已經改完，而沒裝完的 venv 會讓兩支
  # OTA 腳本的 `[ -x $VENV_PY ]` 守門失效（venv 在、paramiko 不在），於是那條船
  # 失去唯一的下載路徑。詳見 lib/wheel_compat.py 的檔頭。
  if [ -z "${PY_VER:-}" ]; then
    : # 直譯器都找不到，上面已經記過一筆，這裡不重複
  else
    WHEEL_REQUIRED=(paramiko bcrypt cryptography pynacl cffi pycparser)
    PY_MM="$("$PYTHON_BIN" -c 'import sys;print("%d.%d"%sys.version_info[:2])')"
    # 目標平台明確傳進去，不讓 checker 從「執行它的直譯器」去猜（見該檔 main() 的註解）。
    run_rc "$PYTHON_BIN" "${SCRIPT_DIR}/lib/wheel_compat.py" \
      --py "$PY_MM" --glibc "$NSSMS_GLIBC" --arch "$(uname -m)" \
      "$WHEELHOUSE" "${WHEEL_REQUIRED[@]}"
    case "$RC" in
      0) ok "wheelhouse 與 $PY_TAG / glibc $NSSMS_GLIBC 相容。" ;;
      *)
        err "wheelhouse 與本機不相容（exit=$RC）；尚未做任何持久變更。"
        err "本機需要的是 $PY_TAG / glibc $NSSMS_GLIBC 的輪子。"
        err "正確做法是為這個 profile 另備一份 wheelhouse："
        err "  deploy/platforms/${NSSMS_PROFILE_ID}/wheelhouse/"
        err "重建方式見 deploy/README.md 的「未來如何更新 / 重建 wheelhouse」。"
        preflight_failures=$((preflight_failures + 1))
        [ "$RC" -ne 6 ] || preflight_rc=6
        ;;
    esac
  fi

  # virtualenv bootstrap 輪子的完整性。**只在確定需要它時**才列為部署前提:已經有
  # virtualenv 的機器不該因為這個目錄少一個檔而卡住(它那時根本用不到)。
  #
  # 為什麼要校驗:它是船上每一個 venv 的前提,而 OTA 走 SFTP —— 少送或截斷一個檔,失敗會
  # 晚到 pip 解析相依那一刻才以「找不到相依」浮出來,而那時已經動過機器了。這裡讓它提早、
  # 明確地失敗,與 tmux debs 用的是同一支校驗器。
  if [ -n "$PYTHON_BIN" ] && command -v "$PYTHON_BIN" >/dev/null 2>&1 \
     && ! "$PYTHON_BIN" -m virtualenv --version >/dev/null 2>&1; then
    if [ -z "$VENV_WHEELS" ]; then
      err "$PYTHON_BIN 沒有 virtualenv,而找不到 virtualenv bootstrap 輪子目錄。"
      err "應位於 deploy/virtualenv_wheels/ 或 platforms/${NSSMS_PROFILE_ID}/virtualenv_wheels/。"
      preflight_failures=$((preflight_failures + 1))
    elif [ ! -f "$VENV_WHEELS/MANIFEST.txt" ]; then
      # 舊離線包沒有這份 manifest。缺它只是少一道校驗,不該讓那些包一次全部失效。
      warn "$VENV_WHEELS 沒有 MANIFEST.txt,略過完整性校驗(舊離線包可能沒有這份)。"
    elif ! nssms_verify_flat_manifest "$VENV_WHEELS" "$VENV_WHEELS/MANIFEST.txt" \
            '*.whl' "virtualenv bootstrap 輪子"; then
      err "virtualenv bootstrap 輪子校驗未通過;尚未做任何持久變更。"
      err "重建方式見 deploy/README.md 的「未來如何更新 / 重建 wheelhouse」。"
      preflight_failures=$((preflight_failures + 1))
    fi
  fi

  run_rc bash "$SCRIPT_DIR/install_tmux_offline.sh" --check-only --profile-dir "$PROFILE_DIR"
  case "$RC" in
    0|5) ok "tmux profile 與本機 ABI 驗證通過。" ;;
    *)
      err "tmux preflight 失敗（exit=$RC）；尚未執行 dpkg。"
      preflight_failures=$((preflight_failures + 1))
      [ "$RC" -ne 6 ] || preflight_rc=6
      ;;
  esac

  if [ "$preflight_failures" -ne 0 ]; then
    err "離線部署 preflight 共發現 $preflight_failures 個問題；未執行任何持久變更。"
    # 無人模式降級:preflight 驗的是**離線包**(wheelhouse / virtualenv bootstrap /
    # tmux deb)。一次不完整的 SFTP 下載少一個 .whl，就會讓 sudoers、docker 群組、
    # polkit 這些與離線包毫無關係的項目一起永遠補不上 —— 而那幾項正是這個模式存在的
    # 唯一理由。所以這裡只放棄階段 B，階段 A 照巡。
    if [ "$UNATTENDED" -eq 1 ]; then
      warn "--unattended：階段 B（venv）本輪略過，階段 A 的一次性設定照常補裝。"
      UNATTENDED_SKIP_VENV=1
      UNATTENDED_FAIL=$((UNATTENDED_FAIL + 1))
    else
      exit "$preflight_rc"
    fi
  else
    ok "雙平台 tmux 離線資產 preflight 通過。"
  fi

  # 【--check-only 刻意不在這裡結束】6668f85(Bionic/Jammy 的 tmux 離線安裝)曾在這裡加一個
  # exit 0,於是 --check-only 只走完 preflight 就回家 —— 而階段 A 那 15 處「只回報、不動作」
  # 的分支從此變成**從沒被執行過的死碼**,`--check-only` 也答不出這台機器現在是什麼狀態。
  # 原設計的結束點在 stage_wheelhouse_and_venv(wheel 校驗之後),那才是「只驗證,不安裝」
  # 的完整範圍。這裡只印一行,讓它繼續往下走。
  if [ "$CHECK_ONLY" -eq 1 ]; then
    info "--check-only：preflight 通過;繼續以唯讀方式巡一遍一次性設定的現況。"
  fi

}

# --- 船舶基本資訊檔（vessel_basic_info.json）檢查 / 互動建立 ----------------
# 剛啟動就先確認它存在且內容正確（需含非空的 vsl_name / ipc）；
# 缺少或內容不正確時，以互動問答讓使用者輸入並建立該檔。
# 印出現有內容；有效回傳 0、檔案不存在回傳 3、內容不正確回傳 2、
# 「欄位有效但處於接管中」回傳 4。
#
# 為什麼需要區分 4:身分檔現在同時承載接管旗標(failover / failover_since)。若只檢查
# vsl_name/ipc 非空，一台帶著 failover=true 的機器重新部署會被判定「有效，沿用現有內容」
# ——**靜默保留接管狀態**。而重新部署幾乎總是意味著機器被重裝、搬移或換角色，那個旗標
# 幾乎確定是殘留;殘留下去會讓本機一直以 emer 角色啟動、與對方形成雙主。
vessel_info_show() {
  "$PYTHON_BIN" - "$VESSEL_INFO" <<'PY'
import json, sys
path = sys.argv[1]
try:
    with open(path, encoding="utf-8") as f:
        info = json.load(f)
except FileNotFoundError:
    sys.exit(3)
except Exception as e:  # noqa
    print(f"內容無法解析：{e}")
    sys.exit(2)
if not isinstance(info, dict):
    print("內容不是 JSON 物件")
    sys.exit(2)
for k, v in info.items():
    print(f"{k} = {v}")
missing = [k for k in ("vsl_name", "ipc") if not str(info.get(k, "")).strip()]
if missing:
    print("缺少或為空的必要欄位：" + ", ".join(missing))
    sys.exit(2)
# 真假白名單與 scheduler/failover/role.py 的 is_failover_on() 一致。
if str(info.get("failover", "")).strip().lower() in {"true", "1", "yes"}:
    sys.exit(4)
sys.exit(0)
PY
}

# 清除身分檔的接管旗標（只移除那兩個欄位，不動 ipc / vsl_name）。
clear_failover_flag() {
  "$PYTHON_BIN" - "$VESSEL_INFO" <<'PY'
import json, os, sys
path = sys.argv[1]
with open(path, encoding="utf-8") as f:
    info = json.load(f)
for key in ("failover", "failover_since", "failover_since_iso"):
    info.pop(key, None)
tmp = path + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(info, f, ensure_ascii=False, indent=2)
    f.write("\n")
os.replace(tmp, path)   # 原子替換，避免任何讀者看到半寫檔
PY
}

vessel_get() {  # $1=key → 印出現有值（去頭尾空白），讀取失敗則印空字串
  "$PYTHON_BIN" - "$VESSEL_INFO" "$1" <<'PY' 2>/dev/null || true
import json, sys
try:
    info = json.load(open(sys.argv[1], encoding="utf-8"))
    print(str(info.get(sys.argv[2], "")).strip())
except Exception:
    print("")
PY
}

prompt_field() {  # $1=提示文字 $2=key → 結果放進 REPLY_VAL（不可為空，有舊值則當預設）
  local cur val
  cur="$(vessel_get "$2")"
  while true; do
    if [ -n "$cur" ]; then
      read -r -p "  $1 [$cur]: " val || val=""
      val="${val:-$cur}"
    else
      read -r -p "  $1: " val || val=""
    fi
    val="$(printf '%s' "$val" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    if [ -n "$val" ]; then REPLY_VAL="$val"; return 0; fi
    warn "  不可為空，請重新輸入。"
  done
}

create_vessel_info() {
  if [ ! -t 0 ]; then
    err "非互動終端機，無法以問答建立船舶資訊檔。"
    err "請手動建立 $VESSEL_INFO ，內容範例：{\"vsl_name\": \"WH289\", \"ipc\": \"IPC-1\"}"
    exit 1
  fi
  # 本函式是整檔覆寫（只寫 vsl_name / ipc），所以會連帶清掉接管旗標。這在「內容不正確
  # 要重建」的路徑上正是想要的效果，但必須明說 —— 否則使用者不會知道自己剛剛結束了接管。
  # 註：A4 的「只碰兩個欄位、絕不新建」規則約束的是 heartbeat.py 與 failover_ctl.sh
  # 這兩個自動寫入者；deploy 是身分檔的產生者，整檔覆寫是刻意的例外。
  if [ -f "$VESSEL_INFO" ] && grep -q '"failover"' "$VESSEL_INFO" 2>/dev/null; then
    warn "注意：重建身分檔會一併清除接管旗標（failover / failover_since）。"
    warn "若本機正在替對方接管，重建後角色會回到正常值。"
  fi
  local vsl ipc
  while true; do
    echo ""
    info "請輸入船舶基本資訊："
    prompt_field "船名 vsl_name（例：WH289）" "vsl_name"; vsl="$REPLY_VAL"
    prompt_field "IPC 代號 ipc（例：IPC-1）"  "ipc";      ipc="$REPLY_VAL"
    echo ""
    echo "  即將寫入 $VESSEL_INFO ："
    echo "    vsl_name = $vsl"
    echo "    ipc      = $ipc"
    if ask_yn "  確認無誤？[Y/n] " Y; then break; fi
    warn "重新輸入。"
  done
  mutating "建立/覆寫船舶基本資訊檔"
  mkdir -p "$(dirname "$VESSEL_INFO")"
  VSL_NAME="$vsl" IPC="$ipc" "$PYTHON_BIN" - "$VESSEL_INFO" <<'PY'
import json, os, sys
data = {"vsl_name": os.environ["VSL_NAME"], "ipc": os.environ["IPC"]}
with open(sys.argv[1], "w", encoding="utf-8") as f:
    json.dump(data, f, ensure_ascii=False, indent=2)
    f.write("\n")
PY
  ok "已建立/更新船舶基本資訊檔：$VESSEL_INFO"
}

# --check-only 的承諾是「只驗證，不安裝」（見檔頭用法）。以下這一整段「一次性設定」
# 會建立身分檔、清除接管旗標、刪除舊格式狀態檔、佈署 systemd unit 與 sudoers ——
# 全部都是變更。所以 --check-only 一律只回報現況、不執行任何動作。
#
# 這個 guard 是後補的：CHECK_ONLY 原本要到 venv 那一段才被檢查，於是 --check-only 會
# 一路把身分檔與 systemd 都改掉。加入「清除接管旗標」「刪除舊格式狀態檔」之後風險升級
# ——對一台真的正在接管中的船,那會直接讓它失去接管。
announce_check_only() {
  DRYRUN_NOTE=""
  if [ "$CHECK_ONLY" -eq 1 ]; then
    DRYRUN_NOTE="（--check-only：只回報，不執行）"
    echo ""
    info "--check-only：以下一次性設定只回報現況，不做任何變更。"
  fi
}

stage_vessel_info() {
  echo ""
  info "檢查船舶基本資訊檔 ..."
  VESSEL_RC=0
  VESSEL_OUT="$(vessel_info_show)" || VESSEL_RC=$?
  [ -n "$VESSEL_OUT" ] && printf '%s\n' "$VESSEL_OUT" | sed 's/^/       /'
  if [ "$CHECK_ONLY" -eq 1 ]; then
    case "$VESSEL_RC" in
      0) ok   "船舶基本資訊檔有效。" ;;
      4) warn "船舶基本資訊檔有效，但**帶著 failover 接管旗標** —— 本機會以 emer 角色啟動。$DRYRUN_NOTE" ;;
      3) warn "找不到船舶基本資訊檔；正式部署時會以互動問答建立。$DRYRUN_NOTE" ;;
      *) warn "船舶基本資訊檔內容不正確；正式部署時會重新建立。$DRYRUN_NOTE" ;;
    esac
  elif [ "$VESSEL_RC" -eq 0 ]; then
    ok "船舶基本資訊檔有效，沿用現有內容。"
  elif [ "$VESSEL_RC" -eq 4 ]; then
    # 欄位有效，但帶著接管旗標。重新部署幾乎總是意味著機器被重裝、搬移或換角色，
    # 所以預設清除;真的正在接管中(對方確實故障)才選 n。
    echo ""
    warn "══════════════════ 本機處於接管狀態 ══════════════════"
    warn "身分檔帶有 failover 旗標，本機會以 emer 角色啟動（等同對方的完整服務清單）。"
    warn "═══════════════════════════════════════════════════"
    # 不猜預設值,把證據給操作者。成本是不對稱的:
    #   誤清 → 若對方真的死了,船上立刻失去那些服務,而且沒有任何告警(安靜的嚴重故障)
    #   誤留 → 啟動器每次都印雙主警告、巡檢 24 小時後升 WARN、status 直接顯示(很吵,可回復)
    # 所以預設保留(Enter = N),並先跑一次唯讀的 status 讓操作者看對方到底活不活著。
    FAILOVER_CTL="${SHARE_DIR}/scheduler/failover/failover_ctl.sh"
    if [ -f "$FAILOVER_CTL" ]; then
      echo ""
      info "先確認對方是否還活著（failover_ctl.sh status，唯讀）："
      # 唯讀查詢，對端沒回應時會回非 0 —— 那正是我們要給操作者看的資訊，不是錯誤。
      bash "$FAILOVER_CTL" status 2>&1 | sed 's/^/       /' || true
    fi
    echo ""
    warn "判讀:"
    warn "  * 上面顯示對方**有回應** → 這個旗標是殘留,應該清除(否則兩台同時跑同一批服務)"
    warn "  * 上面顯示對方**無回應** → 本機可能真的在替它接管,清除會讓船上失去那些服務"
    if [ ! -t 0 ]; then
      warn "非互動終端機：不擅自更動身分檔，保留現狀。"
      warn "如需清除請執行：bash $FAILOVER_CTL clear"
    fi
    # 預設 N（保留）—— 誤清是安靜的嚴重故障，誤留是很吵但可回復的，見上方成本分析。
    if ask_yn "  清除接管旗標？（不確定就按 Enter 保留，之後可用 failover_ctl.sh clear）[y/N] " N; then
      mutating "清除身分檔的接管旗標"
      if clear_failover_flag; then
        ok "已清除接管旗標（vsl_name / ipc 未變更）。"
        info "角色要生效仍需執行：bash ${SHARE_DIR}/scheduler/reboot_launcher.sh --reconcile"
      else
        warn "清除失敗，保留現狀。請改用 failover_ctl.sh clear 處理。"
      fi
    else
      warn "保留接管旗標。本機將繼續以 emer 角色啟動。"
    fi
  elif [ "$UNATTENDED" -eq 1 ]; then
    # 身分檔是所有角色判定的根（require_base_ipc / effective_role 都讀它）。沒有它，
    # 後面每一個「這台該不該裝」的判斷都會 fail-open 成 ipc1 —— 那會在錯的機器上裝錯
    # 的東西。所以這是無人模式唯一的硬中止:做不了正確的事，就什麼都不要做。
    err "船舶基本資訊檔無效或不存在（rc=$VESSEL_RC），--unattended 不以問答建立。"
    err "這台機器需要先由人跑一次 deploy_offline.sh 建立身分:$VESSEL_INFO"
    UNATTENDED_FAIL=$((UNATTENDED_FAIL + 1))
    stage_summary_unattended
    exit 1
  elif [ "$VESSEL_RC" -eq 3 ]; then
    warn "找不到船舶基本資訊檔，將以互動問答建立。"
    create_vessel_info
  else
    warn "船舶基本資訊檔內容不正確，將重新建立。"
    create_vessel_info
  fi
}

# --- 由身分檔推導出的兩個顯示值 --------------------------------------------
# 刻意算在這裡（而不是總結段）:兩者都只依賴身分檔，而身分檔到上一行才定案
#（可能剛被建立、也可能剛清掉接管旗標）。
#
# DEPLOY_VSL_UPPER 原本在總結段才賦值，但**啟動流程的提示比它早 200 行**就要用它判斷
# 「本機是不是 CLINK 開發機」—— 那裡讀到的一直是空字串（寫成 ${DEPLOY_VSL_UPPER:-}
# 所以 set -u 也不會抱怨），於是那句「開發機不會下載程式碼」的警告從來沒印出過。
# effective_role.sh 與 vessel_get 都是唯讀的，提前呼叫不影響 --check-only 的承諾。
compute_identity() {
  EFFECTIVE_ROLE_SH="${SHARE_DIR}/scheduler/failover/effective_role.sh"
  if [ -f "$EFFECTIVE_ROLE_SH" ]; then
    DEPLOY_ROLE="$(bash "$EFFECTIVE_ROLE_SH" --quiet 2>/dev/null || echo "（判定失敗）")"
  else
    DEPLOY_ROLE="（找不到 effective_role.sh）"
  fi
  # 開發機(CLINK)的 OTA 守門會讓「第一次開機自動下載程式碼」這件事不成立,後面要據此提醒。
  DEPLOY_VSL_UPPER="$(printf '%s' "$(vessel_get vsl_name)" | tr '[:lower:]' '[:upper:]')"
}

# --- booster 完整性(A1b;deploy/booster_integrity.py)----------------------------
# sftp_transfer 與 scheduler 是 OTA 的控制面:其他專案都靠它們下載,它們也靠自己下載自己。
# 實測過,main.py 被截成 0 byte 時整條路徑沒有任何一層報警 —— 空的 .py 執行起來 rc=0,
# run_all_downloads 回報「全部成功」、health_check 的 import 照樣 PASS,而下載器就是 main.py,
# 所以永遠抓不回好的版本。同大小的 bit rot 則會被下載的略過分支永遠當成「已完整下載」。
# 換句話說,「每日 warm 會把壞檔更新回來」只對「大小變了、而且下載器本身還能跑」的檔成立。
#
# 這一步拿發佈端的 VERSION.stamp.json(每檔 sha256)比對;什麼算損毀、什麼只是更新到一半
# 的不一致,判定規則在 booster_integrity.py 檔頭,這裡不重寫第二份。
#
# 【排在這裡】純讀取,所以 --check-only 也跑;排在 stage_scheduler_units 之前,因為那一步
# 要拿 scheduler 的安裝器與 unit 檔去改系統 —— 先讓人看到它們是不是完整的。
#
# 【不是部署的必要條件】比照 stage_teamviewer:沒有任何 exit。擋下部署修不好壞檔,反而讓
# 後面無關的補裝也停擺。損毀在無人模式下記進 UNATTENDED_FAIL —— 離開碼 1、unit 變 failed,
# automation_health_check 撿得到;人工部署則大聲印出來並附修法。
#
# 【一定要看結論行,不能只看離開碼】檢查器自己也可能被截成 0 byte,而那樣執行起來就是
# rc=0、什麼都不印 —— 正是它要抓的那種無聲失效。沒有 `BOOSTER_INTEGRITY status=` 那一行
# 就當成檢查器損毀。
stage_booster_integrity() {
  local checker="$SCRIPT_DIR/booster_integrity.py" out verdict
  local -a args=("$PROJECT_DIR" "$SHARE_DIR/scheduler")
  BOOSTER_INTEGRITY_STATUS="未執行"
  echo ""
  info "檢查 booster(sftp_transfer / scheduler)完整性:對照發佈端的 VERSION.stamp.json ..."
  # 狀態檔記住每個不一致第一次出現的時間:同一個不一致持續 3 天就不可能是「更新進行中」,
  # 升級為 FAIL(見 booster_integrity.py 的〈持續不一致〉)。放 .env/:不在 OTA 範圍內。
  # CLINK 帶 --dev:工作樹本來就跟發佈版不同,不計持續。
  if [ "${DEPLOY_VSL_UPPER:-}" = "CLINK" ]; then
    args+=(--dev)
  else
    args+=(--state "$SHARE_DIR/.env/booster_integrity_state.json")
    # 修復:把壞檔在下載 manifest 標成失效,下一輪 warm 整份重抓覆蓋(不刪檔、不改名)。
    # 要拿 launcher.lock —— warm 下載時持有它;nssms-deploy-reconcile 開跑前會先停 warm。
    # --check-only 承諾不做任何變更,所以只回報。
    [ "$CHECK_ONLY" -eq 1 ] || args+=(--repair --lock "$SHARE_DIR/.env/launcher.lock")
  fi
  RC=0
  out="$("$PYTHON_BIN" "$checker" "${args[@]}" 2>&1)" || RC=$?
  [ -n "$out" ] && printf '%s\n' "$out"
  verdict="$(printf '%s\n' "$out" | grep -E '^BOOSTER_INTEGRITY status=' | tail -1 || true)"
  if [ -z "$verdict" ]; then
    BOOSTER_INTEGRITY_STATUS="檢查器本身損毀或缺席(沒有結論行,exit=$RC)"
    err "$BOOSTER_INTEGRITY_STATUS:$checker"
    err "這支檔也隨 sftp_transfer 的 OTA 散佈 —— 它壞了,代表同一棵樹上的其他檔也值得懷疑。"
    unattended_note_fail "booster 完整性檢查器沒有交出結論(exit=$RC)" || true
    return
  fi
  case "$RC" in
    0)
      BOOSTER_INTEGRITY_STATUS="OK"
      [ "${DEPLOY_VSL_UPPER:-}" = "CLINK" ] && BOOSTER_INTEGRITY_STATUS="OK(開發機:只看空檔與語法)"
      ok "booster 完整性:$BOOSTER_INTEGRITY_STATUS"
      ;;
    2)
      BOOSTER_INTEGRITY_STATUS="有不一致(未確認損毀;$(printf '%s' "$verdict" | grep -oE 'mismatch=[0-9]+ skew=[0-9]+ missing=[0-9]+ unverified=[0-9]+'))"
      warn "booster 完整性:$BOOSTER_INTEGRITY_STATUS"
      warn "  多半是鏡像更新到一半(warm 下一輪會補齊)。同一個不一致持續 3 天,下一次部署會自動"
      warn "  升級為 FAIL 並判讀是本機損毀還是岸端那份壞了。"
      ;;
    1)
      BOOSTER_INTEGRITY_STATUS="⚠ 損毀 $(printf '%s' "$verdict" | grep -oE 'corrupt=[0-9]+' | cut -d= -f2) 個、持續不一致 $(printf '%s' "$verdict" | grep -oE 'persistent=[0-9]+' | cut -d= -f2 || true) 個(見上方 [CORRUPT] / [PERSISTENT])"
      err "booster 完整性:$BOOSTER_INTEGRITY_STATUS"
      local repaired
      repaired="$(printf '%s' "$verdict" | grep -oE 'repaired=[0-9]+' | cut -d= -f2 || true)"
      if [ "${repaired:-0}" -gt 0 ]; then
        BOOSTER_INTEGRITY_STATUS="$BOOSTER_INTEGRITY_STATUS;已排程 $repaired 個檔在下一輪 warm 重抓"
        err "  已自動排程 $repaired 個檔在下一輪 warm 整份重抓(見上方 [REPAIR])。下一次部署會再驗一次。"
        err "  main.py / downloader.py 本身壞了的話下載器跑不動,由 update_booster 的 last-good 修。"
        err "  要立即修(不等 warm),或 [PERSISTENT] 指向岸端的檔,用下面的人工修法:"
      else
        err "  下一輪 OTA **不一定**修得好:同大小的壞檔會被略過,而 main.py 壞了下載器根本跑不動。"
        err "  修法(擇一):"
      fi
      err "    * 下載器還能跑時,強制重抓那幾個檔(樣式同 ignore 檔,例 'reboot_script/update_booster.sh'):"
      # 用 VENV_DIR 而不是 VENV_PY:後者到階段 B 才賦值,set -u 下在這裡讀它會直接中止部署。
      err "        cd $PROJECT_DIR && \"$VENV_DIR/bin/python\" main.py --cli --mode download \\"
      err "            --config config/<sftp|scheduler>_download_settings.json --force-redownload '<相對路徑>'"
      err "    * main.py / downloader.py 本身壞了:從同船另一台 IPC 或離線包複製該檔(路徑相同)。"
      err "    * [PERSISTENT] 說「岸端那份可能本身就壞了」的:重抓只會抓回同一份,先修岸端 STANDARD。"
      unattended_note_fail "booster 有損毀的檔($verdict)" || true
      ;;
    *)
      BOOSTER_INTEGRITY_STATUS="無法判斷(exit=$RC)"
      err "booster 完整性:$BOOSTER_INTEGRITY_STATUS"
      unattended_note_fail "booster 完整性檢查無法判斷(exit=$RC)" || true
      ;;
  esac
}

# --- 舊格式的接管狀態檔（已廢除）------------------------------------------
# 若 .env/ 是從舊機複製過來的，這個檔會讓新機被 heartbeat 遷移成「接管中」——
# 首次部署的機器不該繼承別台的接管狀態。
# 【移除條件】全隊確認升級完成後，連同 scheduler/failover/role.py 的遷移碼一起刪掉。
stage_legacy_failover_state() {
  LEGACY_FAILOVER="${SHARE_DIR}/.env/failover_state.json"
  if [ -f "$LEGACY_FAILOVER" ]; then
    echo ""
    warn "偵測到舊格式的接管狀態檔：$LEGACY_FAILOVER"
    warn "它已廢除。若保留，heartbeat 啟動時會把它遷移成本機的接管狀態。"
    warn "判讀與上面同一個道理:若 .env/ 是從舊機複製過來的,這是殘留,該刪;"
    warn "若本機真的在替一台死掉的對端接管,刪掉就會失去接管。"
    warn "保留是可回復的（遷移後會出現在 failover_ctl.sh status 與巡檢報告裡）,所以預設保留。"
    legacy_del=1   # 1 = 保留（預設）
    if [ "$CHECK_ONLY" -eq 1 ]; then
      warn "$DRYRUN_NOTE 正式部署時會詢問是否刪除。"
    else
      [ -t 0 ] || warn "非互動終端機：不擅自刪除，保留現狀。"
      ask_yn "  刪除它？（不確定就按 Enter 保留）[y/N] " N && legacy_del=0
    fi
    if [ "$legacy_del" -eq 0 ]; then
      mutating "刪除舊格式接管狀態檔"
      rm -f "$LEGACY_FAILOVER" && ok "已刪除 $LEGACY_FAILOVER"
    else
      warn "保留舊格式接管狀態檔。heartbeat 啟動時會把它遷移進身分檔;"
      warn "若確認是殘留,遷移後執行:bash ${SHARE_DIR}/scheduler/failover/failover_ctl.sh clear"
    fi
  fi
}

# --- 開機自動執行設定（scheduler/install_autostart.sh） --------------------
# 與船舶資訊檔一樣，是需要使用者留意的一次性設定：詢問是否設定開機自動啟動
# （systemd user service + linger）。install_autostart.sh 具冪等性，可重複執行。
#
# 以 --require-linger 呼叫，讓 install_autostart.sh 用離開碼區分結果，deploy 才能
# 「掌握」實際成功狀態(而非只知道有沒有崩)。deploy 端僅據以警告、不中斷部署。
#   0 = 完全成功(service enabled + linger on)
#   3 = user service 已裝，但 linger 未開啟(開機免登入自動執行需要它)
#   4 = 設定失敗(找不到腳本 / 無法寫入 unit / user manager 不可用)
#   2 = install_autostart.sh 參數錯誤
# AUTOSTART_STATUS 供最後的部署總結顯示；先給預設值(set -u 下需先定義)。
stage_autostart() {
  AUTOSTART_INSTALLER="${SHARE_DIR}/scheduler/install_autostart.sh"
  AUTOSTART_STATUS="未執行"
  echo ""
  info "檢查開機自動執行設定 ..."
  if [ ! -f "$AUTOSTART_INSTALLER" ]; then
    warn "找不到 $AUTOSTART_INSTALLER ，略過開機自動執行設定。"
    AUTOSTART_STATUS="略過（找不到安裝腳本）"
  elif [ "$CHECK_ONLY" -eq 1 ]; then
    # --check-only 不佈署 unit；改用安裝器自己的 --check-only 回報現況
    #（它會一併檢查啟動器的必要檔案是否齊全,缺就回 4）。
    run_rc bash "$AUTOSTART_INSTALLER" --check-only
    AUTOSTART_RC="$RC"
    [ "$AUTOSTART_RC" -eq 0 ] \
      && AUTOSTART_STATUS="現況正常$DRYRUN_NOTE" \
      || AUTOSTART_STATUS="現況有問題（rc=$AUTOSTART_RC）$DRYRUN_NOTE"
  elif ! sudo_obtainable; then
    # 取不到 sudo：不擅自更動 systemd / linger，僅提示手動指令。
    warn "無人可輸入 sudo 密碼（無終端機且無密碼檔），略過開機自動執行設定。"
    warn "如需設定，請手動執行：bash $AUTOSTART_INSTALLER"
    AUTOSTART_STATUS="略過（非互動終端機）"
  elif ask_yn "  是否設定開機自動啟動 scheduler（reboot_launcher.sh）？[Y/n] " Y; then
    # 捕捉離開碼判讀結果；install_autostart.sh 於非互動/無權限時不會中斷，
    # 這裡即使回非 0 也只警告，不影響 sftp_transfer 的部署結果。
    mutating "佈署 nssms-boot user unit"
    run_rc bash "$AUTOSTART_INSTALLER" --require-linger
    AUTOSTART_RC="$RC"
    case "$AUTOSTART_RC" in
      0) ok   "開機自動執行：已設定並啟用（service enabled + linger on）"
         AUTOSTART_STATUS="已啟用" ;;
      3) warn "開機自動執行：user service 已安裝，但 linger 未開啟；請手動執行 sudo loginctl enable-linger $(id -un)"
         AUTOSTART_STATUS="部分完成（linger 未開啟）" ;;
      4) warn "開機自動執行：設定失敗（rc=4）。可能原因:"
         warn "  * 缺少啟動器必要檔案(reboot_launcher.sh / reboot_script/roles.conf /"
         warn "    failover/effective_role.sh)—— 離線包不完整,見上方 install_autostart 的明細"
         warn "  * 找不到腳本 / 無法寫入 unit / systemd user manager 不可用"
         AUTOSTART_STATUS="設定失敗（rc=4）" ;;
      2) warn "開機自動執行：install_autostart.sh 參數錯誤（rc=2）"
         AUTOSTART_STATUS="設定失敗（參數錯誤）" ;;
      *) warn "開機自動執行：未預期的結果（rc=$AUTOSTART_RC），請檢視上方訊息"
         AUTOSTART_STATUS="未知（rc=$AUTOSTART_RC）" ;;
    esac
  else
    info "略過開機自動執行設定。日後可執行：bash $AUTOSTART_INSTALLER"
    AUTOSTART_STATUS="使用者略過"
  fi
}

# --- 一次性遷移：舊的 clink_* 系統服務 → nssms 常駐服務 --------------------
# alarm / board / button 原本是 /etc/systemd/system/ 下的三支 system unit（clink_*），
# 現已收編為 scheduler/services/ 的 user unit。這一步把舊的停掉並移除。
#
# **必須排在 install_services.sh 之前**：舊 unit 還活著時，新的 alarm/board 會撞 port
# （`OSError: [Errno 98] Address already in use`）。
#
# 順帶把使用者加進 gpio 群組：nssms-button 跑的 btn 是用 libgpiod 開 /dev/gpiochip*，
# 那些節點是 root:gpio 660，所以「gpio 群組成員」就足夠 —— 不需要保留一支 root unit、
# 不需要 sudoers 白名單。注意群組變更只對**新** session 生效，所以 button 可能要到
# 重登入 / 重開機才會起來（那是預期行為，不是失敗）。
#
# 冪等：舊 unit 不存在、使用者已在群組時，整段安靜跳過。
LEGACY_UNITS=(clink_alarm_controller clink_board_server clink_button)
MIGRATE_STATUS="未執行"

legacy_present() {  # 回傳 0 = 至少還有一支舊 unit 存在
  local u
  for u in "${LEGACY_UNITS[@]}"; do
    [ -f "/etc/systemd/system/${u}.service" ] && return 0
  done
  return 1
}
gpio_needed() {  # 回傳 0 = 需要加入 gpio 群組
  getent group gpio >/dev/null 2>&1 || return 1   # 沒有 gpio 群組就不用加
  id -nG "$(id -un)" | tr ' ' '\n' | grep -qx gpio && return 1
  return 0
}

stage_clink_migration() {
  echo ""
  info "檢查舊 clink_* 系統服務的遷移狀態 ..."
  if ! legacy_present && ! gpio_needed; then
    ok "無需遷移（舊 clink_* 不存在，且已在 gpio 群組）。"
    MIGRATE_STATUS="無需遷移"
  elif [ "$CHECK_ONLY" -eq 1 ]; then
    legacy_present && warn "仍存在舊 clink_* 系統服務（需遷移）：$(
      for u in "${LEGACY_UNITS[@]}"; do
        [ -f "/etc/systemd/system/${u}.service" ] && printf '%s ' "$u"
      done)"
    gpio_needed && warn "使用者 $(id -un) 尚未加入 gpio 群組（nssms-button 需要）。"
    MIGRATE_STATUS="待遷移$DRYRUN_NOTE"
  elif ! sudo_obtainable; then
    warn "無人可輸入 sudo 密碼（無終端機且無密碼檔），略過 clink_* 遷移。"
    warn "如需遷移，請手動執行："
    warn "  sudo systemctl disable --now ${LEGACY_UNITS[*]}"
    warn "  sudo rm -f /etc/systemd/system/clink_{alarm_controller,board_server,button}.service"
    warn "  sudo usermod -aG gpio $(id -un)   # 之後需重登入或重開機"
    MIGRATE_STATUS="略過（非互動終端機）"
  else
    legacy_present && warn "偵測到舊的 clink_* 系統服務，它們與新的 nssms 常駐服務會撞 port。"
    gpio_needed && info "另外需把 $(id -un) 加進 gpio 群組（nssms-button 讀 GPIO 用）。"
    if ask_yn "  現在執行遷移（停用並移除舊 clink_*、加入 gpio 群組）？（需輸入一次密碼）[Y/n] " Y; then
      mutating "停用移除舊 clink_* system unit / 加入 gpio 群組"
      MIGRATE_RC=0
      if legacy_present; then
        # 舊 unit 可能已經 disable 或本來就沒 enable，disable 失敗不算錯。
        sudo systemctl disable --now "${LEGACY_UNITS[@]}" 2>/dev/null || true
        for u in "${LEGACY_UNITS[@]}"; do
          sudo rm -f "/etc/systemd/system/${u}.service" || MIGRATE_RC=1
        done
        sudo systemctl daemon-reload || MIGRATE_RC=1
        if [ "$MIGRATE_RC" -eq 0 ]; then
          ok "已停用並移除舊 clink_* 系統服務。"
        else
          warn "舊 clink_* 移除時有項目失敗，請檢視上方訊息。"
        fi
      fi
      if gpio_needed; then
        run_rc sudo usermod -aG gpio "$(id -un)"
        if [ "$RC" -eq 0 ]; then
          ok "已把 $(id -un) 加進 gpio 群組。"
          warn "群組變更只對新 session 生效 —— nssms-button 要到重登入/重開機才會起來。"
        else
          warn "加入 gpio 群組失敗（exit=$RC），nssms-button 將無法讀取 GPIO。"
          MIGRATE_RC=1
        fi
      fi
      [ "$MIGRATE_RC" -eq 0 ] && MIGRATE_STATUS="已遷移" \
                              || MIGRATE_STATUS="部分完成"
    else
      warn "略過遷移。**新的 alarm / board 常駐服務會因 port 被舊 clink_* 佔用而起不來。**"
      MIGRATE_STATUS="使用者略過（新服務會撞 port）"
    fi
  fi
}

# --- docker 群組（scheduler/install_docker_group.sh） ----------------------
# web 平台的 docker compose 現在由 reboot_script/start_web_docker.sh 在開機流程中啟動,
# 而那支腳本跑在 systemd user session 裡 —— 沒有終端機、無法輸入 sudo 密碼。所以
# `sudo docker compose up -d`（web/site/install.sh 的做法）在開機流程裡行不通,必須讓
# 使用者本身就是 docker 群組成員。
#
# 語意與上面那段的「加入 gpio 群組」完全相同,擺在它後面是刻意的:兩者都是群組變更、
# 都需要密碼、都要重開機才生效,操作者一次看完一組同類型的事。
#
# 冪等：已在群組時安裝器自己會判斷並安靜跳過（rc=0）。
# 這一步失敗不中斷部署：web 起不來不影響 SHM / radar / 心跳等主要服務。
stage_docker_group() {
  DOCKER_GROUP_INSTALLER="${SHARE_DIR}/scheduler/install_docker_group.sh"
  DOCKER_GROUP_STATUS="未執行"
  echo ""
  info "檢查 docker 群組（web 平台開機自啟的前提）..."
  if [ ! -f "$DOCKER_GROUP_INSTALLER" ]; then
    warn "找不到 $DOCKER_GROUP_INSTALLER ，略過 docker 群組設定。"
    warn "web 平台將無法由開機流程啟動（仍可人工 sudo docker compose up -d）。"
    DOCKER_GROUP_STATUS="略過（找不到安裝腳本）"
  elif [ "$CHECK_ONLY" -eq 1 ]; then
    run_rc bash "$DOCKER_GROUP_INSTALLER" --check-only
    DOCKER_RC="$RC"
    case "$DOCKER_RC" in
      0) DOCKER_GROUP_STATUS="已就緒" ;;
      3) DOCKER_GROUP_STATUS="已加入，待重開機生效" ;;
      4) DOCKER_GROUP_STATUS="docker 未安裝$DRYRUN_NOTE" ;;
      *) DOCKER_GROUP_STATUS="未加入$DRYRUN_NOTE" ;;
    esac
  elif ! sudo_obtainable; then
    warn "無人可輸入 sudo 密碼（無終端機且無密碼檔），略過 docker 群組設定。"
    warn "如需設定，請手動執行：bash $DOCKER_GROUP_INSTALLER"
    DOCKER_GROUP_STATUS="略過（非互動終端機）"
  else
    # 先唯讀探一次:已就緒/已加入待重開機/沒 docker 這三種情況都不需要問任何問題。
    run_rc bash "$DOCKER_GROUP_INSTALLER" --check-only >/dev/null 2>&1
    DOCKER_RC="$RC"
    if [ "$DOCKER_RC" -eq 0 ]; then
      ok "docker 群組已就緒（$(id -un) 可直接使用 docker）。"
      DOCKER_GROUP_STATUS="已就緒"
    elif [ "$DOCKER_RC" -eq 3 ]; then
      ok "docker 群組已設定，等重開機後生效。"
      DOCKER_GROUP_STATUS="已加入，待重開機生效"
    elif [ "$DOCKER_RC" -eq 4 ]; then
      warn "本機沒有 docker（或沒有 docker 群組），略過。web 平台無法在此機器上啟動。"
      DOCKER_GROUP_STATUS="docker 未安裝"
    else
      if ask_yn "  把 $(id -un) 加進 docker 群組（web 平台開機自啟的前提）？（需輸入一次密碼）[Y/n] " Y; then
        mutating "把使用者加進 docker 群組"
        run_rc bash "$DOCKER_GROUP_INSTALLER"
        DOCKER_RC="$RC"
        case "$DOCKER_RC" in
          0) ok "docker 群組已就緒。"
             DOCKER_GROUP_STATUS="已就緒" ;;
          3) ok "已加入 docker 群組；群組變更只對新 session 生效 —— 需重開機。"
             warn "在重開機之前，start_web_docker.sh 會因權限不足而起不來 web 平台（預期行為）。"
             DOCKER_GROUP_STATUS="已加入，待重開機生效" ;;
          *) warn "docker 群組設定失敗（exit=$DOCKER_RC），web 平台將無法由開機流程啟動。"
             DOCKER_GROUP_STATUS="失敗（exit=$DOCKER_RC）" ;;
        esac
      else
        info "略過 docker 群組設定。日後可執行：bash $DOCKER_GROUP_INSTALLER"
        warn "未加入群組時，開機流程中的 web 平台（start_web_docker.sh）會起不來。"
        DOCKER_GROUP_STATUS="使用者略過"
      fi
    fi
  fi
}

# --- 無人值守開機的兩個前提（scheduler 的兩支一次性 root 設定器）------------
# 這兩支修的是同一件事的兩半:**開機那一刻沒有人登入圖形桌面**。同一份程式碼在
# autologin=true 的機台上會成功、在 false 的機台上每次都失敗,而那個逐機設定從來沒有被
# 宣告過(CLINK/WHA02=true、WH332=false,三台的來源與交付時序沒有紀錄)。
#
#   * 資料碟掛載 —— 這顆碟 HintSystem=true,polkit 套用的是
#     org.freedesktop.udisks2.filesystem-mount-**system**,三條路預設全要 admin 認證。
#     於是掛載只在「開機那一刻該使用者剛好有一個帶認證代理的圖形 session」時才成功。
#     install_udisks_mount_policy.sh 補一份本機授權覆蓋把那個前提移除(WH332 實機驗收過)。
#   * 實體桌面 —— 沒有 autologin 的機台開機後 :0 上坐的是 GDM greeter(身分是 gdm,不是
#     使用者),使用者根本還沒有 X display。WH335 實測開機 07:11、圖形登入 07:44,中間
#     33 分鐘任何要開視窗的服務都會秒退。install_gdm_autologin.sh 設定 GDM 自動登入。
#
# 證據:scheduler/docs/nvme-boot-mount-incident.md §1/§2.1/§4、
#       scheduler/docs/ecdis-x-display-without-autologin.md。
#
# 【兩題都預設 Y,因為兩者都是船機的應然狀態,不是選項】
#   * polkit 授權:它只放行「掛這顆碟」這一個 action 給這一個帳號,沒有其他曝險;少了它,
#     radar / ecdis / wave / web 會在下一次開機一起死,而且沒有任何錯誤訊息。
#   * 自動登入:**全船隊的機器都應該是開的**。這台是駕駛台的操作終端,開機後要自己進到
#     桌面把該顯示的東西顯示出來 —— 沒有人會在開機後跑去鍵盤前打密碼。實測 false 的機台
#     (WH332)不是誰做過的保安決定,而是**安裝時的設定失誤**:那個逐機漂移從來沒有被
#     宣告過,也沒有人負責(CLINK/WHA02=true、WH332=false,三台的來源與交付時序沒有紀錄,
#     見事故報告 §2.1「另一項」)。它一關,後續一整排要開視窗的服務都起不來。
#     所以這一題的提示不是「要不要開」,而是「偵測到這台沒開 —— 這是裝錯了,現在補」。
#
# 【這一段只負責裝,絕不宣告修好了】兩支修的東西**都只有重開機才驗得出來**,而部署流程
# 最後那一次啟動不是重開機。所以總結只會說「已安裝,待重開機驗證」。
#
# 兩支的離開碼契約相同(刻意對齊,這裡才能用同一套 case 判讀):
#   0 就緒/成功  1 尚未就緒或失敗  2 參數錯誤  3 需要 root  4 前提不成立  5 沙盒守衛
#   6 無從判定(讀不到 → **不代表沒裝**)
# 這一步失敗不中斷部署:它修的是「下一次開機」,不是這一次部署。
stage_unattended_boot() {
  MOUNT_POLICY_INSTALLER="${SHARE_DIR}/scheduler/install_udisks_mount_policy.sh"
  GDM_AUTOLOGIN_INSTALLER="${SHARE_DIR}/scheduler/install_gdm_autologin.sh"
  MOUNT_POLICY_STATUS="未執行"
  GDM_AUTOLOGIN_STATUS="未執行"

  echo ""
  info "檢查無人值守開機的兩個前提（資料碟掛載授權 / GDM 自動登入）..."

  # 兩支 --status 需要的權限不同:polkit 那份住在 0700 的 50-local.d，一般使用者連列都列
  # 不出來（它會誠實回 6「無從判定」而不是「沒安裝」——「看不到」不等於「沒有」）;
  # GDM 的 custom.conf 是 0644，一般使用者就讀得到。所以先試 sudo -n（前面幾個階段多半
  # 已經把憑證快取住了），拿不到就退回一般身分，讓安裝器自己去回報無從判定。
  unattended_probe() {  # $1 = 安裝器路徑；結果留在全域 RC
    if sudo -n true 2>/dev/null; then
      run_rc sudo -n bash "$1" --status
    else
      run_rc bash "$1" --status
    fi
  }

  # ---- (1) 資料碟掛載的 polkit 授權 ----
  if [ ! -f "$MOUNT_POLICY_INSTALLER" ]; then
    warn "找不到 $MOUNT_POLICY_INSTALLER ，略過資料碟掛載授權。"
    warn "這台的資料碟將繼續依賴「開機那一刻有圖形登入」——autologin=false 的機台每次開機都掛不上。"
    MOUNT_POLICY_STATUS="略過（找不到安裝腳本）"
  else
    unattended_probe "$MOUNT_POLICY_INSTALLER" >/dev/null 2>&1
    MP_RC="$RC"
    if [ "$CHECK_ONLY" -eq 1 ]; then
      case "$MP_RC" in
        0) MOUNT_POLICY_STATUS="已就緒" ;;
        4) MOUNT_POLICY_STATUS="前提不成立（polkit 0.106+ 或帳號問題）$DRYRUN_NOTE" ;;
        6) MOUNT_POLICY_STATUS="無從判定（讀不到 50-local.d）$DRYRUN_NOTE" ;;
        *) MOUNT_POLICY_STATUS="尚未安裝$DRYRUN_NOTE" ;;
      esac
    elif [ "$MP_RC" -eq 0 ]; then
      ok "資料碟掛載授權已就緒。"
      MOUNT_POLICY_STATUS="已就緒"
    elif [ "$MP_RC" -eq 4 ]; then
      warn "資料碟掛載授權的前提不成立（polkit 0.106+ 或帳號問題）——安裝器會說明原因:"
      warn "  bash $MOUNT_POLICY_INSTALLER --status"
      MOUNT_POLICY_STATUS="前提不成立（未安裝）"
    elif ! sudo_obtainable; then
      warn "無人可輸入 sudo 密碼（無終端機且無密碼檔），略過資料碟掛載授權。"
      warn "如需安裝，請手動執行:sudo bash $MOUNT_POLICY_INSTALLER"
      MOUNT_POLICY_STATUS="略過（非互動終端機）"
    elif ask_yn "  安裝資料碟掛載的 polkit 授權？不裝的話,autologin=false 的機台每次開機都掛不上碟（需輸入一次密碼）[Y/n] " Y; then
      mutating "安裝資料碟掛載的 polkit 授權"
      run_rc sudo bash "$MOUNT_POLICY_INSTALLER"
      MP_RC="$RC"
      case "$MP_RC" in
        0) ok "資料碟掛載授權已安裝——**要重開機後看開機快照才算驗證過**。"
           MOUNT_POLICY_STATUS="已安裝，待重開機驗證" ;;
        4) warn "前提不成立，未安裝（安裝器已說明原因）。"
           MOUNT_POLICY_STATUS="前提不成立（未安裝）" ;;
        *) warn "資料碟掛載授權安裝失敗（exit=$MP_RC）。"
           MOUNT_POLICY_STATUS="失敗（exit=$MP_RC）" ;;
      esac
    else
      info "略過資料碟掛載授權。日後可執行:sudo bash $MOUNT_POLICY_INSTALLER"
      warn "在那之前,這台的資料碟仍依賴「開機那一刻有帶認證代理的圖形 session」。"
      MOUNT_POLICY_STATUS="使用者略過"
    fi
  fi

  # ---- (2) GDM 自動登入 ----
  echo ""
  if [ ! -f "$GDM_AUTOLOGIN_INSTALLER" ]; then
    warn "找不到 $GDM_AUTOLOGIN_INSTALLER ，略過 GDM 自動登入設定。"
    warn "舊的離線包不帶這一支;若這台沒開自動登入,開機後不會有使用者的圖形 session。"
    warn "請以較新的離線包重跑,或人工設定 /etc/gdm3/custom.conf 的 AutomaticLoginEnable=true。"
    GDM_AUTOLOGIN_STATUS="略過（找不到安裝腳本）"
  else
    # 這一支的 --status 不需要 root（custom.conf 是 0644），所以直接跑,不去動 sudo 憑證。
    run_rc bash "$GDM_AUTOLOGIN_INSTALLER" --status >/dev/null 2>&1
    GA_RC="$RC"
    if [ "$CHECK_ONLY" -eq 1 ]; then
      case "$GA_RC" in
        0) GDM_AUTOLOGIN_STATUS="已開啟" ;;
        4) GDM_AUTOLOGIN_STATUS="前提不成立（不是 GDM 或設定檔異常）$DRYRUN_NOTE" ;;
        6) GDM_AUTOLOGIN_STATUS="無從判定（讀不到 custom.conf）$DRYRUN_NOTE" ;;
        *) GDM_AUTOLOGIN_STATUS="未開啟$DRYRUN_NOTE" ;;
      esac
    elif [ "$GA_RC" -eq 0 ]; then
      ok "GDM 自動登入已開啟。"
      GDM_AUTOLOGIN_STATUS="已開啟"
    elif [ "$GA_RC" -eq 4 ]; then
      warn "GDM 自動登入的前提不成立（這台可能不是 GDM,或設定檔沒有 [daemon] 段）:"
      warn "  bash $GDM_AUTOLOGIN_INSTALLER --status"
      GDM_AUTOLOGIN_STATUS="前提不成立（未設定）"
    elif ! sudo_obtainable; then
      warn "無人可輸入 sudo 密碼（無終端機且無密碼檔），略過 GDM 自動登入設定。"
      warn "如需設定，請手動執行:sudo bash $GDM_AUTOLOGIN_INSTALLER"
      GDM_AUTOLOGIN_STATUS="略過（非互動終端機）"
    else
      # 【這一題的問法】見本函式檔頭:autologin=false 不是一個選項,是一台裝錯的機器。
      # 所以提示先說「這台沒開」是異常,再問要不要補 —— 而不是中性地問「要不要開」,
      # 那會讓操作者以為兩個答案一樣好。
      warn "這台**沒有開自動登入** —— 全船隊的機器都應該是開的,這通常是安裝時的設定失誤。"
      warn "沒開的後果:開機後 :0 上坐的是 GDM greeter,使用者的桌面根本不存在,"
      warn "在有人手動登入之前,任何要開視窗的服務都會秒退（WH335 實測那段是 33 分鐘）。"
      if ask_yn "  現在補上 GDM 自動登入（$(id -un)）？（需輸入一次密碼）[Y/n] " Y; then
        mutating "設定 GDM 自動登入"
        run_rc sudo bash "$GDM_AUTOLOGIN_INSTALLER"
        GA_RC="$RC"
        case "$GA_RC" in
          0) ok "GDM 自動登入已設定——**下次開機生效**（本腳本刻意不重啟 gdm3,那會殺掉當下的圖形 session）。"
             GDM_AUTOLOGIN_STATUS="已設定，待重開機生效" ;;
          4) warn "前提不成立，未設定（安裝器已說明原因）。"
             GDM_AUTOLOGIN_STATUS="前提不成立（未設定）" ;;
          *) warn "GDM 自動登入設定失敗（exit=$GA_RC）。"
             GDM_AUTOLOGIN_STATUS="失敗（exit=$GA_RC）" ;;
        esac
      else
        info "略過 GDM 自動登入。日後可執行:sudo bash $GDM_AUTOLOGIN_INSTALLER --user $(id -un)"
        warn "**這台會以一個已知不完整的狀態交船**:開機後不會有使用者的圖形 session,"
        warn "要開視窗的服務一律起不來(setup_display 會短等就 exit 0 —— 那是它的預期行為,"
        warn "不是開機失敗,所以 log 上也不會有紅字告訴你這件事)。"
        GDM_AUTOLOGIN_STATUS="**使用者略過（這台會缺自動登入）**"
      fi
    fi
  fi
}

# --- 週期排程設定（scheduler/install_timers.sh + sudoers 白名單） ----------
# 與開機自動執行同屬「需使用者留意的一次性設定」：
#   1) install_timers.sh 佈署/啟用 systemd user timer（純 user 層，免 root）。
#   2) reboot / teamviewer 這兩支 timer 需 root，改由極窄的 /etc/sudoers.d 白名單
#      放行；安裝白名單需一次性輸入密碼（sudo）——趁部署互動時一併完成。
# 兩步皆冪等；非互動終端機時不擅自更動，僅印出手動指令。
stage_scheduler_units() {
  TIMERS_INSTALLER="${SHARE_DIR}/scheduler/install_timers.sh"
  SERVICES_INSTALLER="${SHARE_DIR}/scheduler/install_services.sh"
  SUDOERS_SRC="${SHARE_DIR}/scheduler/etc/nssms-scheduler.sudoers"
  SUDOERS_DST="/etc/sudoers.d/nssms-scheduler"
  SCHED_STATUS="未執行"
  SUDOERS_STATUS="未執行"
  SERVICES_STATUS="未執行"
  echo ""
  info "檢查週期排程設定 ..."
  if [ ! -f "$TIMERS_INSTALLER" ]; then
    warn "找不到 $TIMERS_INSTALLER ，略過週期排程設定。"
    SCHED_STATUS="略過（找不到安裝腳本）"
  elif [ "$CHECK_ONLY" -eq 1 ]; then
    # --check-only 不佈署 timer、不裝 sudoers、不重啟 heartbeat;只回報現況。
    run_rc bash "$TIMERS_INSTALLER" --check-only
    SCHED_STATUS="僅回報現況$DRYRUN_NOTE"
    [ -f "$SUDOERS_DST" ] && SUDOERS_STATUS="已存在" || SUDOERS_STATUS="未安裝$DRYRUN_NOTE"
    if [ -f "$SERVICES_INSTALLER" ]; then
      run_rc bash "$SERVICES_INSTALLER" --check-only
      SERVICES_STATUS="僅回報現況$DRYRUN_NOTE"
    else
      SERVICES_STATUS="略過（找不到安裝腳本）"
    fi
  elif ! sudo_obtainable; then
    warn "無人可輸入 sudo 密碼（無終端機且無密碼檔），略過週期排程設定。"
    warn "如需設定，請手動執行：bash $TIMERS_INSTALLER"
    warn "reboot / teamviewer 需 sudo 白名單，見 $SUDOERS_SRC 檔頭安裝說明。"
    SCHED_STATUS="略過（非互動終端機）"
  elif ask_yn "  是否設定週期排程與 IPC1↔IPC2 接管（IPC3 只裝通用 timer，不啟用心跳/failover）？[Y/n] " Y; then
    # 三個動作(timer / sudoers / 常駐服務)刻意只問一題:它們是同一個概念單位,分開問只會
    # 讓操作者面對三個不知道能不能各自拒絕的問題。
    mutating "佈署 timer / sudoers / 常駐服務"

    # (1) 佈署 / 啟用 timer（user 層，免 root；失敗只警告不中斷部署）
    run_rc bash "$TIMERS_INSTALLER"
    TIMERS_RC="$RC"
    if [ "$TIMERS_RC" -eq 0 ]; then
      ok "週期排程 timer 已佈署並啟用。"
      SCHED_STATUS="已啟用"
    else
      warn "週期排程 timer 設定有項目失敗（exit=$TIMERS_RC），請檢視上方訊息。"
      SCHED_STATUS="部分完成（exit=$TIMERS_RC）"
    fi

    # (2) sudo 白名單（reboot / teamviewer 需要；此步需輸入密碼一次）
    echo ""
    if [ ! -f "$SUDOERS_SRC" ]; then
      warn "找不到 $SUDOERS_SRC ，略過 sudo 白名單安裝。"
      warn "未安裝白名單時，reboot / teamviewer 兩支 timer 會因 sudo 需密碼而失敗。"
      SUDOERS_STATUS="略過（找不到來源檔）"
    else
      # 先把「這台機器應該長的樣子」渲染出來,才能拿去跟已安裝的那份比對。
      #   * 開頭的使用者欄位:來源檔預設 mic-733ao,換人也正確。
      #   * 規則裡內嵌的絕對路徑:白名單是**逐字比對**指令路徑的,只換使用者欄位而不換
      #     路徑的話,換名機器上的規則會指到不存在的 /home/mic-733ao/...,sudo 永遠比對
      #     不到(失敗方向安全:清不掉、資料保留,但那一條規則等於沒裝)。
      CUR_USER="$(id -un)"
      TMP_SUDOERS="$(mktemp)"
      sed -e "s/^mic-733ao /${CUR_USER} /" \
          -e "s#/home/mic-733ao/#${HOME%/}/#g" "$SUDOERS_SRC" > "$TMP_SUDOERS"

      # 【為什麼不是「檔案存在就沿用」】改版前這裡只看 $SUDOERS_DST 存不存在,存在就完全
      # 不比對內容。於是白名單一旦裝過,**任何後續新增的規則都永遠傳不到已部署的船上**
      # ——而失敗是靜默的:那條規則對應的功能只會安靜地不動作。實際踩到的是
      # nssms-shipboard-alert-upload 的第三條規則(清 UPLOAD_DATA_DIR):沒有它,上傳與
      # 驗證都成功、清空卻失敗,包裹目錄會無限成長,而 timer 每小時重試一次。
      #
      # cmp 需要讀 /etc/sudoers.d/ 底下的檔(0440 root:root,一般使用者讀不到),所以用
      # sudo -n:此時 sudo 憑證通常已被前面幾個階段(linger / clink 遷移 / docker 群組)
      # 快取住,比對不需要再問一次密碼。無法免密碼比對時就落到下面的安裝分支——寧可多問
      # 一次密碼、重裝一份內容相同的檔案,也不要漏掉規則。內容相同時完全不動作。
      if [ -f "$SUDOERS_DST" ] && sudo -n cmp -s "$TMP_SUDOERS" "$SUDOERS_DST" 2>/dev/null; then
        ok "sudo 白名單已是最新（$SUDOERS_DST），無需變更。"
        SUDOERS_STATUS="已是最新"
        rm -f "$TMP_SUDOERS"
      elif ask_yn "  timer 需 sudo 白名單（reboot / teamviewer / 清理 upload_data），現在安裝或更新？（需輸入一次密碼）[Y/n] " Y; then
        mutating "安裝/更新 sudo 白名單"
        # 先驗證語法（絕不安裝壞掉的 sudoers，以免打壞整個 sudo）。
        if sudo visudo -c -f "$TMP_SUDOERS" >/dev/null 2>&1; then
          if sudo install -m 0440 -o root -g root "$TMP_SUDOERS" "$SUDOERS_DST"; then
            ok "已安裝/更新 sudo 白名單：$SUDOERS_DST"
            SUDOERS_STATUS="已安裝"
          else
            warn "sudo 白名單安裝失敗（install 失敗）。"
            SUDOERS_STATUS="安裝失敗"
          fi
        else
          warn "sudo 白名單語法驗證未通過，未安裝（避免打壞 sudo）。"
          SUDOERS_STATUS="驗證失敗（未安裝）"
        fi
        rm -f "$TMP_SUDOERS"
      else
        info "略過 sudo 白名單安裝。日後可依 $SUDOERS_SRC 檔頭說明手動安裝。"
        SUDOERS_STATUS="使用者略過"
        rm -f "$TMP_SUDOERS"
      fi
    fi

    # (3) 常駐服務（user 層,免 root）：
    #     nssms-heartbeat（僅實體 IPC1/IPC2 佈署，角色自動分派；IPC3 為 N/A）
    #     nssms-alarm-controller / nssms-board-server / nssms-button
    #       （硬體實體綁 IPC-1，由 install_services.sh 依 NSSMS-BaseIPC 判定）
    #
    #     舊 clink_* 的停用**必須排在這之前**（見上方一次性遷移段）：舊的 system unit 還
    #     活著時，新 unit 會撞 port。這裡只負責裝。
    echo ""
    if [ "$UNATTENDED" -eq 1 ]; then
      # 無人模式**絕不跑完整安裝**:install_services.sh 是無條件 restart(沒有內容比對,見其
      # 檔頭),每天呼叫一次等於每天重啟 heartbeat / alarm-controller / board-server / button。
      # 新增、更新常駐服務仍由開機時的 update_booster --apply-only 負責(nssms-reboot 每 5 天)。
      #
      # 例外只有一個方向:**依船策略停用**(scheduler docs/vessel-policy.md §7.5)。
      # `--policy-off` 只停用並移除策略停用的服務,不安裝、不 enable、不 restart 任何東西,
      # 其他服務一個指令都不收 —— 所以每天跑也安全。沒有它的話,岸端停用一支常駐服務
      # (例如 2026-12 新船的 ECDIS 截圖)要等到下一次開機,最長 5 天。恢復(keep / default)
      # 仍然只在開機:「每天都可能起一支服務」不是每日補裝該有的權限。
      #
      # scheduler 與 sftp_transfer 是各自的 OTA task,版本必然會錯開:舊版 install_services.sh
      # 不認得 --policy-off(會以 exit 2 拒絕),所以先看它認不認得,不認得就照舊略過。
      if [ ! -f "$SERVICES_INSTALLER" ]; then
        warn "找不到 $SERVICES_INSTALLER ，略過常駐服務。"
        SERVICES_STATUS="略過（找不到安裝腳本）"
      elif ! grep -qF -- '--policy-off)' "$SERVICES_INSTALLER"; then
        info "--unattended：跳過常駐服務（scheduler 還不支援 --policy-off；開機時的 update_booster 會處理）。"
        SERVICES_STATUS="略過（scheduler 太舊，不支援 --policy-off；開機時處理）"
      else
        info "--unattended：常駐服務只套用依船策略停用（--policy-off；其他服務不碰、不重啟）。"
        PO_RC=0
        PO_OUT="$(bash "$SERVICES_INSTALLER" --policy-off 2>&1)" || PO_RC=$?
        printf '%s\n' "$PO_OUT"
        # 摘要行的字樣是 install_services.sh --policy-off 的介面(scheduler 的
        # tests/test_install_services.sh 3c 釘著),兩邊要一起改。
        PO_SUM="$(printf '%s\n' "$PO_OUT" | grep -o '本次停用 [0-9]* 支、原本就停用 [0-9]* 支' | tail -1 || true)"
        if [ "$PO_RC" -eq 0 ]; then
          SERVICES_STATUS="只套用依策略停用：${PO_SUM:-完成}（其他常駐服務不碰）"
        else
          SERVICES_STATUS="依策略停用失敗（exit=$PO_RC）${PO_SUM:+：$PO_SUM}"
          unattended_note_fail "常駐服務的依策略停用失敗（install_services.sh --policy-off exit=$PO_RC）" || true
        fi
      fi
    elif [ ! -f "$SERVICES_INSTALLER" ]; then
      warn "找不到 $SERVICES_INSTALLER ，略過常駐服務安裝。"
      SERVICES_STATUS="略過（找不到安裝腳本）"
    else
      run_rc bash "$SERVICES_INSTALLER"
      SV_RC="$RC"
      if [ "$SV_RC" -eq 0 ]; then
        ok "常駐服務已佈署並啟用（heartbeat / alarm / board / button）。"
        SERVICES_STATUS="已啟用"
      else
        warn "常駐服務安裝有項目失敗（exit=$SV_RC），請檢視上方訊息。"
        SERVICES_STATUS="部分完成（exit=$SV_RC）"
      fi
    fi
  else
    info "略過週期排程設定。日後可執行：bash $TIMERS_INSTALLER"
    SCHED_STATUS="使用者略過"
  fi
}

# --- tmux 離線補齊（deploy/install_tmux_offline.sh + debs/） ----------------
# scheduler 的整個開機服務模型建立在 tmux 之上:每一支 reboot_script/start_*.sh 都以
# `tmux new-session` 啟動,reboot_launcher.sh 以 `tmux has-session` 做差異對帳。少了它,
# 啟動流程會一項一項 exit 2,而啟動器對個別失敗是「記錄並繼續」—— 於是總結看起來只是
# 「有項目失敗」,要交叉三份 log 才會發現原因是缺一個指令。船上又沒有對外網路,
# `apt install tmux` 不成立,所以這件事在船上原本**無法自救**。
#
# 語意與上面兩段的群組設定同一類:一次性、需要密碼、由專用安裝器負責。tmux 是啟動
# 前提，所以缺 sudo 或 dpkg 失敗時整份部署必須停止，不再留下「部署成功但全無 session」。
#
# **必須排在 stage_launch_decision 之前**:那一題的提示要據 TMUX_STATUS 警告操作者
# 「現在按 Y 立刻啟動,session 型專案會全部起不來」。
#
# 冪等:tmux 已可用時安裝器自己會判斷並安靜跳過（rc=0），這裡不問任何問題。
# 離開碼見 install_tmux_offline.sh 檔頭:0 就緒 / 4 離線包不完整 /
# 5 (--check-only) 待安裝 / 6 平台不相容 / 1 失敗。
stage_tmux() {
  TMUX_INSTALLER="${SCRIPT_DIR}/install_tmux_offline.sh"
  TMUX_STATUS="未執行"
  echo ""
  info "檢查 tmux（scheduler 所有 session 型專案的前提）..."
  if [ ! -f "$TMUX_INSTALLER" ]; then
    warn "找不到 $TMUX_INSTALLER ，略過 tmux 檢查。"
    warn "若本機沒有 tmux，啟動流程的 session 型專案會全部起不來。"
    TMUX_STATUS="略過（找不到安裝腳本）"
    return
  fi
  # preflight 已做過全套 asset/ABI probe；這裡再判斷現有 tmux 能否保留。
  run_rc bash "$TMUX_INSTALLER" --check-only --profile-dir "$PROFILE_DIR"
  TMUX_RC="$RC"
  if [ "$TMUX_RC" -eq 0 ]; then
    ok "tmux 已可用（$(tmux -V 2>/dev/null || echo '版本未知')）。"
    TMUX_STATUS="已就緒"
    return
  fi
  # 【這裡以前假設「只可能是正式部署」】那個假設來自 --check-only 曾在 preflight 就結束;
  # 早退拿掉之後,--check-only 會走到這裡,而下面是安裝路徑(ask_yn → mutating → dpkg)。
  # 沒有這道分支,--check-only 會在 mutating 當場中止並印「內部錯誤」。
  if [ "$CHECK_ONLY" -eq 1 ]; then
    warn "本機的 tmux **不可用**（exit=$TMUX_RC）—— 所有 session 型專案都會起不來。$DRYRUN_NOTE"
    TMUX_STATUS="不可用（exit=$TMUX_RC）$DRYRUN_NOTE"
    return
  fi
  warn "本機的 tmux 不可用 —— 所有 session 型專案（shm / radar / wave / ecdis / flag）都起不來。"
  if [ "$TMUX_RC" -ne 5 ]; then
    err "tmux 狀態或離線資產異常（exit=$TMUX_RC），停止部署。"
    if unattended_note_fail "tmux 狀態或離線資產異常（exit=$TMUX_RC）"; then
      TMUX_STATUS="不可用（exit=$TMUX_RC）"
      return
    fi
    exit "$TMUX_RC"
  fi
  if ! [ -t 0 ]; then
    info "無人在鍵盤前：只有 sudo 已預先授權（密碼檔或既有憑證）時才裝得起來。"
  elif ! ask_yn "  現在以隨附的 deb 離線安裝 tmux？（需輸入一次密碼）[Y/n] " Y; then
    err "tmux 是完整部署的必要條件；使用者取消安裝，停止部署。"
    exit 1
  fi
  mutating "以 dpkg 離線安裝 tmux"
  run_rc bash "$TMUX_INSTALLER" --profile-dir "$PROFILE_DIR"
  TMUX_RC="$RC"
  if [ "$TMUX_RC" -ne 0 ]; then
    err "tmux 安裝失敗（exit=$TMUX_RC），停止部署。"
    if unattended_note_fail "tmux 安裝失敗（exit=$TMUX_RC）"; then
      TMUX_STATUS="安裝失敗（exit=$TMUX_RC）"
      return
    fi
    exit "$TMUX_RC"
  fi
  ok "tmux 已安裝並通過 session 能力測試（dpkg）。"
  TMUX_STATUS="已安裝（dpkg / $NSSMS_PROFILE_ID）"
}

# --- apt 依賴修復(scheduler/install_apt_repair.sh)-----------------------
# 規格在 scheduler 的 docs/apt-health.md §5。有些船上的 apt 依賴是斷的(2026-07-24 有人手動
# dpkg -i 一包離線 deb,把 libc6 / libudev1 / openssh-client 升了上去,依賴它們同版的沒跟),
# 而 apt 只要有任何一筆斷掉就拒絕安裝任何東西 —— 下一步的 TeamViewer 更新就是被它擋下的。
# 所以這一步**排在 stage_teamviewer 之前**:修好了,同一輪的 TeamViewer 模擬就過得了。
#
# 要不要修、修不修得起來全部由 install_apt_repair.sh --status 判斷(依船策略 apt_repair、
# apt 依賴是否真的斷了、修復清單蓋不蓋得到、deb 是否已由 nssms-apt-repair-fetch 下載並驗證、
# 不需要 root 的模擬只動清單內的套件),這裡**不重寫第二份判斷** —— 形狀與 stage_teamviewer 相同。
# 那支腳本的 apt 參數刻意不加 -f(加了會移除 udev、連帶拆掉 84 個套件)並帶 --no-remove。
#
# 【不是部署的必要條件】任何結果都 return:無人模式下失敗記進 UNATTENDED_FAIL、拿不到 sudo
# 記進 UNATTENDED_BLOCKED;人工部署只印出來。
# 【不問 [Y/n]】要不要修由岸端的依船策略決定(預設關,--status 回 7,這一步什麼都不做)。
stage_apt_repair() {
  local installer="${SHARE_DIR}/scheduler/install_apt_repair.sh"
  APT_REPAIR_STATUS="未執行"
  echo ""
  info "檢查 apt 依賴修復(依船策略 apt_repair)..."
  if [ ! -f "$installer" ]; then
    APT_REPAIR_STATUS="略過(這版 scheduler 沒有 install_apt_repair.sh)"
    info "$APT_REPAIR_STATUS"
    return
  fi
  run_rc bash "$installer" --status
  case "$RC" in
    0) APT_REPAIR_STATUS="apt 依賴一致,不用修"; return ;;
    7) APT_REPAIR_STATUS="依船策略沒打開"; return ;;
    4) APT_REPAIR_STATUS="等修復用的 deb 下載(nssms-apt-repair-fetch)"; return ;;
    6) APT_REPAIR_STATUS="不能自動修(原因見上方 --status 輸出)"; return ;;
    5) ;;
    *)
      APT_REPAIR_STATUS="無法判斷(--status exit=$RC)"
      unattended_note_fail "apt 依賴修復的判斷失敗(--status exit=$RC)" || true
      return ;;
  esac
  if [ "$CHECK_ONLY" -eq 1 ]; then
    APT_REPAIR_STATUS="可以修$DRYRUN_NOTE"
    return
  fi
  if ! sudo_obtainable; then
    APT_REPAIR_STATUS="可以修,但這台拿不到 sudo(密碼檔)"
    warn "$APT_REPAIR_STATUS"
    return
  fi
  mutating "以 apt-get 離線補回斷掉的 apt 依賴"
  run_rc bash "$installer"
  case "$RC" in
    0) APT_REPAIR_STATUS="已修好"; ok "apt 依賴已修好。" ;;
    3) APT_REPAIR_STATUS="可以修,但 sudo 沒有預先授權(exit=3)"
       [ "$UNATTENDED" -eq 1 ] && UNATTENDED_BLOCKED=$((UNATTENDED_BLOCKED + 1)) ;;
    *) APT_REPAIR_STATUS="修復失敗(exit=$RC)"
       err "apt 依賴修復失敗(exit=$RC);--no-remove 之下沒有移除任何東西,明天這一輪會再試。"
       unattended_note_fail "apt 依賴修復失敗(exit=$RC)" || true ;;
  esac
}

# --- TeamViewer 更新(scheduler/install_teamviewer.sh)---------------------
# 規格在 scheduler 的 docs/teamviewer-update.md。這一步是那份規格裡唯一需要 root 的地方:
# 要不要裝、裝不裝得起來全部由 install_teamviewer.sh --status 判斷(依船策略
# teamviewer_update、已安裝版本、架構、deb 是否已由 nssms-teamviewer-fetch 下載並驗證、
# 不需要 root 的模擬安裝),這裡**不重寫第二份判斷** —— 只把它的離開碼翻成總結的一欄,
# 可以裝時再以 sudo 呼叫它一次(比照 stage_tmux)。
#
# 【不是部署的必要條件】TeamViewer 更新失敗不該讓部署中止,所以這一步任何結果都 return:
# 無人模式下失敗記進 UNATTENDED_FAIL(unit 會是 failed,岸端看得到),拿不到 sudo 記進
# UNATTENDED_BLOCKED(sudo_obtainable 自己記);人工部署只印出來。
#
# 【不問 [Y/n]】要不要更新由岸端的依船策略決定,不是現場的人。策略沒打開時 --status 回 7,
# 這一步什麼都不做 —— 那也是整個船隊的預設。
stage_teamviewer() {
  local installer="${SHARE_DIR}/scheduler/install_teamviewer.sh"
  TEAMVIEWER_STATUS="未執行"
  echo ""
  info "檢查 TeamViewer 更新(依船策略 teamviewer_update)..."
  if [ ! -f "$installer" ]; then
    TEAMVIEWER_STATUS="略過(這版 scheduler 沒有 install_teamviewer.sh)"
    info "$TEAMVIEWER_STATUS"
    return
  fi
  run_rc bash "$installer" --status
  case "$RC" in
    0) TEAMVIEWER_STATUS="已是目標版本"; return ;;
    7) TEAMVIEWER_STATUS="依船策略沒打開"; return ;;
    4) TEAMVIEWER_STATUS="等 deb 下載(nssms-teamviewer-fetch)"; return ;;
    6) TEAMVIEWER_STATUS="不相容,不自動安裝(原因見上方 --status 輸出)"; return ;;
    5) ;;
    *)
      TEAMVIEWER_STATUS="無法判斷(--status exit=$RC)"
      unattended_note_fail "TeamViewer 更新的判斷失敗(--status exit=$RC)" || true
      return ;;
  esac
  if [ "$CHECK_ONLY" -eq 1 ]; then
    TEAMVIEWER_STATUS="可以更新$DRYRUN_NOTE"
    return
  fi
  if ! sudo_obtainable; then
    TEAMVIEWER_STATUS="可以更新,但這台拿不到 sudo(密碼檔)"
    warn "$TEAMVIEWER_STATUS"
    return
  fi
  mutating "以 apt-get 離線更新 TeamViewer"
  run_rc bash "$installer"
  case "$RC" in
    0) TEAMVIEWER_STATUS="已更新"; ok "TeamViewer 已更新。" ;;
    3) TEAMVIEWER_STATUS="可以更新,但 sudo 沒有預先授權(exit=3)"
       [ "$UNATTENDED" -eq 1 ] && UNATTENDED_BLOCKED=$((UNATTENDED_BLOCKED + 1)) ;;
    *) TEAMVIEWER_STATUS="更新失敗(exit=$RC)"
       err "TeamViewer 更新失敗(exit=$RC);原本的版本不受影響,明天這一輪會再試。"
       unattended_note_fail "TeamViewer 更新失敗(exit=$RC)" || true ;;
  esac
}

# --- 18.04 IPC-3 的舊系統殘留(scheduler/cleanup_legacy_ipc3.sh)--------------
# 清掉 mic-730ai 的舊 crontab,再刪 ~/Documents/schedule 底下巢狀的舊 WH_system。適不適用
# (實體 IPC-3、Ubuntu 18.04、mic-730ai)與動作全在那支腳本,這裡只把離開碼翻成總結的一欄。
# 【只在無人模式做】不可逆的刪除不夾在人工部署裡;人工部署只回報現況。
# 【不需要 sudo】所以沒有 sudo_obtainable 閘門 —— 這批機器多數正好沒有密碼檔。
# 【不是部署的必要條件】任何結果都 return。8 = 資料夾還有程式在用、明天再試,不算失敗。
stage_legacy_ipc3() {
  local cleaner="${SHARE_DIR}/scheduler/cleanup_legacy_ipc3.sh"
  LEGACY_IPC3_STATUS="未執行"
  echo ""
  info "檢查 18.04 IPC-3 的舊系統殘留..."
  if [ ! -f "$cleaner" ]; then
    LEGACY_IPC3_STATUS="略過(這版 scheduler 沒有 cleanup_legacy_ipc3.sh)"
    info "$LEGACY_IPC3_STATUS"
    return
  fi
  run_rc bash "$cleaner" --status
  case "$RC" in
    0) LEGACY_IPC3_STATUS="已清完"; return ;;
    6) LEGACY_IPC3_STATUS="不適用"; return ;;
    5) ;;
    *)
      LEGACY_IPC3_STATUS="無法判斷(--status exit=$RC)"
      unattended_note_fail "舊系統殘留的判斷失敗(--status exit=$RC)" || true
      return ;;
  esac
  if [ "$CHECK_ONLY" -eq 1 ] || [ "$UNATTENDED" -ne 1 ]; then
    LEGACY_IPC3_STATUS="待清除(由每日補裝處理)"
    return
  fi
  mutating "清除舊 crontab 與舊 WH_system"
  run_rc bash "$cleaner"
  case "$RC" in
    0) LEGACY_IPC3_STATUS="本次清除完成"; ok "舊系統殘留已清除。" ;;
    8) LEGACY_IPC3_STATUS="crontab 已清;資料夾還有程式在用,明天再試" ;;
    *) LEGACY_IPC3_STATUS="清除失敗(exit=$RC)"
       err "舊系統殘留清除失敗(exit=$RC);明天這一輪會再試。"
       unattended_note_fail "舊系統殘留清除失敗(exit=$RC)" || true ;;
  esac
}

# --- IPC-3 一次性舷梯截圖(scheduler/gangway_snapshot_once.sh)------------------
# 適不適用、做過沒有、最多試幾次全在那支腳本,這裡只把離開碼翻成總結的一欄。不需要 sudo。
# 【排在最後】連不上的攝影機要等逾時,最長約 15 分鐘;放前面會吃掉其他步驟的 TimeoutStartSec。
# 【不是部署的必要條件】任何結果都 return。只在 --unattended 呼叫。
stage_gangway_snapshot() {
  local runner="${SHARE_DIR}/scheduler/gangway_snapshot_once.sh"
  GANGWAY_STATUS="未執行"
  echo ""
  info "檢查 IPC-3 的一次性舷梯截圖..."
  if [ ! -f "$runner" ]; then
    GANGWAY_STATUS="略過(這版 scheduler 沒有 gangway_snapshot_once.sh)"
    info "$GANGWAY_STATUS"
    return
  fi
  run_rc bash "$runner"
  case "$RC" in
    0) GANGWAY_STATUS="已完成" ;;
    6) GANGWAY_STATUS="不適用" ;;
    7) GANGWAY_STATUS="試了 3 次都沒成功,不再試" ;;
    *) GANGWAY_STATUS="失敗(exit=$RC)"
       unattended_note_fail "舷梯截圖失敗(exit=$RC)" || true ;;
  esac
}

# --- 停用 GNOME tracker(scheduler/install_gnome_tracker_off.sh)--------------
# 理由在 scheduler 的 docs/health-recorder.md §0.1:2026-11 四艘凍結的 IPC-1 共 13 次主碟 eMMC 寫回逾時
# (mmc0: cache flush error -110),每一次都緊跟在 GNOME 檔案索引器 tracker 結束之後。
# 要不要停由岸端的依船策略 gnome_tracker_off 決定(預設關,這一步就什麼都不做);判斷與動作
# 全在 install_gnome_tracker_off.sh(--status 的離開碼見其檔頭),這裡**不重寫第二份判斷**,
# 只把離開碼翻成總結的一欄 —— 與 stage_teamviewer 同一個形狀。
#
# 【不需要 sudo】全是 systemctl --user,所以沒有 sudo_obtainable 閘門,無人模式照樣做。
# 【不是部署的必要條件】任何結果都 return;失敗走 unattended_note_fail(unit 會是 failed,岸端看得到)。
# 【可逆】策略關回去時,那支腳本只恢復它自己停掉的單元(人工停的不碰)。
stage_gnome_tracker() {
  local installer="${SHARE_DIR}/scheduler/install_gnome_tracker_off.sh"
  TRACKER_STATUS="未執行"
  echo ""
  info "檢查 GNOME tracker(依船策略 gnome_tracker_off)..."
  if [ ! -f "$installer" ]; then
    TRACKER_STATUS="略過(這版 scheduler 沒有 install_gnome_tracker_off.sh)"
    info "$TRACKER_STATUS"
    return
  fi
  run_rc bash "$installer" --status
  case "$RC" in
    0) TRACKER_STATUS="已停用(依船策略)"; return ;;
    6) TRACKER_STATUS="不適用(這台沒有 tracker)"; return ;;
    7) TRACKER_STATUS="依船策略沒打開"; return ;;
    5) ;;
    *)
      TRACKER_STATUS="無法判斷(--status exit=$RC)"
      unattended_note_fail "GNOME tracker 的判斷失敗(--status exit=$RC)" || true
      return ;;
  esac
  if [ "$CHECK_ONLY" -eq 1 ]; then
    TRACKER_STATUS="需要依船策略變更$DRYRUN_NOTE"
    return
  fi
  mutating "依船策略停用 / 恢復 GNOME tracker(systemctl --user)"
  run_rc bash "$installer"
  case "$RC" in
    0) TRACKER_STATUS="已依船策略套用"; ok "GNOME tracker 已依船策略套用。" ;;
    *) TRACKER_STATUS="套用失敗(exit=$RC)"
       err "GNOME tracker 套用失敗(exit=$RC);明天這一輪會再試。"
       unattended_note_fail "GNOME tracker 套用失敗(exit=$RC)" || true ;;
  esac
}

# --- 靜態 ffmpeg(deploy/install_ffmpeg_offline.sh + static/ffmpeg/)----------
# radar 長錄影要 ffmpeg 的 libx264rgb(無損;radar 每次開錄前自己實測,沒有就記 encoder_unavailable
# 不錄)。船上沒有對外網路,`apt install ffmpeg` 不成立,所以隨 OTA 帶一支 musl 完全靜態的
# ffmpeg / ffprobe,裝到 /usr/local/bin —— 全船所有帳號、所有專案都用得到,不只 radar。
# 判斷與動作全在 install_ffmpeg_offline.sh(離開碼見其檔頭),這裡**不重寫第二份判斷**,
# 只把離開碼翻成總結的一欄 —— 與 stage_teamviewer 同一個形狀。
#
# 【不是部署的必要條件】沒有 ffmpeg 只是長錄影不錄,不該讓部署中止:任何結果都 return;
# 失敗走 unattended_note_fail(unit 會是 failed,岸端看得到),拿不到 sudo 記進 UNATTENDED_BLOCKED。
# 【不問 [Y/n]】同一版已裝好時安裝器安靜回 0;/usr/local/bin 已有別人放的 ffmpeg 時回 8、不覆蓋。
stage_ffmpeg() {
  local installer="${SCRIPT_DIR}/install_ffmpeg_offline.sh"
  FFMPEG_STATUS="未執行"
  echo ""
  info "檢查 ffmpeg(靜態執行檔,裝到 /usr/local/bin;radar 長錄影的前提)..."
  if [ ! -f "$installer" ]; then
    FFMPEG_STATUS="略過(找不到 install_ffmpeg_offline.sh)"
    info "$FFMPEG_STATUS"
    return
  fi
  run_rc bash "$installer" --check-only
  case "$RC" in
    0) FFMPEG_STATUS="已是隨附版本"; return ;;
    8) FFMPEG_STATUS="/usr/local/bin 已有別人放的 ffmpeg,保留不覆蓋"; return ;;
    6) FFMPEG_STATUS="不相容,不安裝(原因見上方輸出)"
       unattended_note_fail "ffmpeg 離線包在本機實測失敗(exit=6)" || true
       return ;;
    5) ;;
    *)
      FFMPEG_STATUS="無法判斷(--check-only exit=$RC)"
      unattended_note_fail "ffmpeg 的判斷失敗(--check-only exit=$RC)" || true
      return ;;
  esac
  if [ "$CHECK_ONLY" -eq 1 ]; then
    FFMPEG_STATUS="可以安裝$DRYRUN_NOTE"
    return
  fi
  if ! sudo_obtainable; then
    FFMPEG_STATUS="可以安裝,但這台拿不到 sudo(密碼檔)"
    warn "$FFMPEG_STATUS"
    return
  fi
  mutating "以靜態執行檔安裝 ffmpeg / ffprobe 到 /usr/local/bin"
  run_rc bash "$installer"
  case "$RC" in
    0) FFMPEG_STATUS="已安裝"; ok "ffmpeg 已安裝到 /usr/local/bin。" ;;
    3) FFMPEG_STATUS="可以安裝,但 sudo 沒有預先授權(exit=3)"
       [ "$UNATTENDED" -eq 1 ] && UNATTENDED_BLOCKED=$((UNATTENDED_BLOCKED + 1)) ;;
    *) FFMPEG_STATUS="安裝失敗(exit=$RC)"
       err "ffmpeg 安裝失敗(exit=$RC);明天這一輪會再試。"
       unattended_note_fail "ffmpeg 安裝失敗(exit=$RC)" || true ;;
  esac
}

# --- 照片同步的 SSH 金鑰（scheduler/install_setup_ssh_key.sh）---------------
# nssms-download-photos.timer（每 4 小時，僅實體 IPC-2）會跑 script/download_photos.sh，
# 而那支腳本以 `ssh -o BatchMode=yes` 連遠端 nsms master —— **沒有金鑰就是立刻失敗**，
# 不會有人在旁邊輸入密碼。所以金鑰必須在這裡（唯一的人工互動視窗）一併設好。
#
# 這一步要輸入的是**遠端主機的密碼**（給 ssh-copy-id），不是本機 sudo —— 與 gpio /
# docker 群組 / sudoers 那幾步性質不同，但同樣「只有現在有人在鍵盤前」。
#
# **只在實體 IPC-2 上做。** 閘門刻意重用 timer 用的同一支 services/require_base_ipc.sh，
# 而不是在這裡自己判一次身分：兩份判定必然有一天不一致，而不一致不會有任何執行期錯誤 ——
# 只會讓某台機器安靜地少設一把金鑰。用 base ipc（而非 DEPLOY_ROLE）也和 timer 一致：
# 接管只寫 failover 旗標、不改 `ipc`，所以 ipc2emer 期間照樣要有金鑰。
#
# 冪等：install_setup_ssh_key.sh 會先以 BatchMode 探測，已就緒就直接回 0、不問密碼，
# 所以重跑部署不會再卡在提示上。
stage_ssh_key() {
  SSH_KEY_INSTALLER="${SHARE_DIR}/scheduler/install_setup_ssh_key.sh"
  BASE_IPC_GATE="${SHARE_DIR}/scheduler/services/require_base_ipc.sh"
  SSH_KEY_STATUS="未執行"
  echo ""
  info "檢查照片同步的 SSH 金鑰（nssms-download-photos 的前提）..."

  if [ ! -f "$SSH_KEY_INSTALLER" ]; then
    warn "找不到 $SSH_KEY_INSTALLER ，略過金鑰設定。"
    warn "若本機是 IPC-2，照片同步排程會每 4 小時失敗一次（ssh 無金鑰可用）。"
    SSH_KEY_STATUS="略過（找不到安裝腳本）"
    return
  fi

  # 角色閘門。找不到閘門腳本時**不擅自代它決定**：照樣往下走，讓安裝器自己判斷
  # （最壞情況是在 IPC-1 上多問一題，比在 IPC-2 上安靜跳過安全得多）。
  if [ -f "$BASE_IPC_GATE" ]; then
    if ! bash "$BASE_IPC_GATE" ipc2 >/dev/null 2>&1; then
      info "本機實體身分不是 IPC-2 —— 照片同步排程不會在此執行，略過金鑰設定。"
      SSH_KEY_STATUS="不適用（非實體 IPC-2）"
      return
    fi
  else
    warn "找不到 $BASE_IPC_GATE ，無法判定實體身分，照樣檢查金鑰。"
  fi

  # 先唯讀探一次：已就緒（rc=0）就什麼都不必問，這是重跑部署時的絕大多數情況。
  run_rc bash "$SSH_KEY_INSTALLER" --check-only
  SSH_KEY_RC="$RC"
  if [ "$SSH_KEY_RC" -eq 0 ]; then
    ok "照片同步的免密碼登入已可用。"
    SSH_KEY_STATUS="已就緒"
    return
  fi

  if [ "$SSH_KEY_RC" -eq 4 ]; then
    # 缺 ssh-copy-id 等指令，問也沒用 —— 沒有工具可以用。
    warn "本機缺少 ssh / ssh-keygen / ssh-copy-id，無法設定金鑰登入。"
    SSH_KEY_STATUS="無法設定（缺 openssh-client）"
    return
  fi

  if [ "$CHECK_ONLY" -eq 1 ]; then
    SSH_KEY_STATUS="尚未設定$DRYRUN_NOTE"
    return
  fi

  if ! ssh_pass_obtainable; then
    # 取不到遠端主機密碼(沒有人、也沒有遠端密碼檔)就放棄並印出手動指令，而不是跑一個
    # 必定失敗的 ssh-copy-id。注意這裡問的是**遠端**密碼 —— 有本機 sudo 不算數。
    warn "無人可輸入遠端主機密碼（無終端機且無遠端密碼檔），略過金鑰設定。"
    warn "如需設定，請手動執行：bash $SSH_KEY_INSTALLER"
    SSH_KEY_STATUS="略過（非互動終端機）"
    return
  fi

  if ! ask_yn "  設定照片同步的 SSH 金鑰登入？（需輸入一次**遠端主機**的密碼）[Y/n] " Y; then
    info "略過金鑰設定。日後可執行：bash $SSH_KEY_INSTALLER"
    warn "在設定之前，nssms-download-photos.timer 每 4 小時會失敗一次（ssh 無金鑰）。"
    SSH_KEY_STATUS="使用者略過（照片同步會失敗）"
    return
  fi

  mutating "產生 SSH 金鑰並複製公鑰到遠端主機"
  run_ssh_key_installer
  SSH_KEY_RC="$RC"
  case "$SSH_KEY_RC" in
    0) ok "照片同步的免密碼登入已設定完成。"
       SSH_KEY_STATUS="已設定" ;;
    4) warn "本機缺少 ssh / ssh-keygen / ssh-copy-id，未設定。"
       SSH_KEY_STATUS="無法設定（缺 openssh-client）" ;;
    *) warn "金鑰設定失敗（exit=$SSH_KEY_RC），照片同步排程會每 4 小時失敗一次。"
       warn "常見原因：遠端主機沒開機、IP 不符、密碼輸入錯誤。日後可重跑：bash $SSH_KEY_INSTALLER"
       SSH_KEY_STATUS="失敗（exit=$SSH_KEY_RC）" ;;
  esac
}

# 跑 install_setup_ssh_key.sh。沒有密碼檔時就是原本那一行(ssh-copy-id 自己去問人)。
#
# 有密碼檔時不能用「把密碼從 stdin 餵進去」—— ssh 不讀 stdin 的密碼，它自己開
# /dev/tty。正規做法是 SSH_ASKPASS，但兩個平台的觸發條件不同，這裡兩邊都滿足:
#   * OpenSSH >= 8.4(Jammy 是 8.9):SSH_ASKPASS_REQUIRE=force 就會用 askpass，有 tty 也算。
#   * OpenSSH <  8.4(Bionic 是 7.6):只有「沒有控制終端機**且** DISPLAY 有值」才會用 ——
#     所以用 setsid 把控制終端機拿掉，並補一個 DISPLAY。
# setsid 要加 -w，否則它立刻回傳 0，安裝結果就永遠是「成功」(--wait 自 util-linux 2.24
# 起有，Bionic/Jammy 都遠超過)。缺 setsid 時退回只靠 REQUIRE=force —— 在 Bionic 上
# 那等於沒有密碼檔，所以會先說一聲。
run_ssh_key_installer() {
  if [ -z "$SSH_ASKPASS_HELPER" ]; then
    run_rc bash "$SSH_KEY_INSTALLER"
    return
  fi
  if command -v setsid >/dev/null 2>&1; then
    run_rc env SSH_ASKPASS="$SSH_ASKPASS_HELPER" SSH_ASKPASS_REQUIRE=force \
      DISPLAY="${DISPLAY:-:0}" setsid -w bash "$SSH_KEY_INSTALLER"
  else
    warn "缺少 setsid：只能靠 SSH_ASKPASS_REQUIRE=force(需要 OpenSSH 8.4 以上)。"
    run_rc env SSH_ASKPASS="$SSH_ASKPASS_HELPER" SSH_ASKPASS_REQUIRE=force \
      DISPLAY="${DISPLAY:-:0}" bash "$SSH_KEY_INSTALLER"
  fi
}

# --- 是否於部署完成後立即執行完整啟動流程（只收集決定，執行在最後面） ------
# 到目前為止只做完「一次性設定」:身分、systemd 骨架、sudoers。各專案的**程式碼、環境安裝
# 與服務啟動**全部在啟動流程裡:
#     reboot_launcher.sh → update_booster.sh(SFTP 拉最新程式碼)→ 依角色套用 update+env+run
# 少了它,部署跑完機器上一個 tmux session 都沒有,而總結卻是一排「已啟用」。
#
# **決定在這裡收集,執行放到最後面。** 理由:接下來的 venv 建置是一長段無人干預的流程,
# 若把詢問放在它之後,操作者就得守在機器前等它跑完才能回答那一題 —— 所有需要人輸入的東西
# 都該集中在最前面。(而且啟動流程本身可能要數分鐘,問完就能一路跑到底。)
#
# 選 n 也不會壞:只要前面的開機 unit 裝成功了,下次開機 nssms-boot 就會跑同一支啟動器。
stage_launch_decision() {
  LAUNCHER="${SHARE_DIR}/scheduler/reboot_launcher.sh"
  LAUNCH_STATUS="未執行"
  LAUNCH_DECISION="skip"
  echo ""
  info "檢查是否於部署完成後立即執行完整啟動流程 ..."
  if [ "$CHECK_ONLY" -eq 1 ]; then
    warn "--check-only:不執行啟動流程。$DRYRUN_NOTE"
    LAUNCH_STATUS="略過（--check-only）"
  elif [ "$RUN_LAUNCH" -eq 0 ]; then
    info "--no-launch:略過啟動流程。"
    LAUNCH_STATUS="略過（--no-launch）"
  elif [ ! -f "$LAUNCHER" ]; then
    warn "找不到 $LAUNCHER ，略過啟動流程。"
    LAUNCH_STATUS="略過（找不到啟動器）"
  elif [ ! -t 0 ]; then
    warn "非互動終端機:不擅自啟動服務。"
    warn "如需啟動請於部署後執行:bash $LAUNCHER"
    LAUNCH_STATUS="略過（非互動終端機）"
  else
    info "它會:掛載資料碟 → SFTP 拉最新程式碼 → 安裝各專案環境 → 啟動服務。"
    info "首次部署沒有 launcher_state.json,所以是全相位套用,可能需要數分鐘。"
    info "會在本腳本的最後、健康檢查之前執行(這之後不再需要你輸入任何東西)。"
    if [ "${DEPLOY_VSL_UPPER:-}" = "CLINK" ]; then
      warn "本機 vsl_name=CLINK(開發機):update_booster 會刻意略過整個 OTA,"
      warn "所以**不會**下載程式碼,只會用機上現有版本啟動。"
    fi
    # 上一步(stage_tmux)剛判定過 tmux。沒有它就沒有 session 可開,現在啟動只會得到一份
    # 「一堆項目失敗」的紀錄 —— 那不是啟動失敗,是前提不成立,值得在按 Y 之前先說清楚。
    case "$TMUX_STATUS" in
      已就緒|已安裝*) ;;
      *)
        warn "本機 tmux 不可用($TMUX_STATUS):session 型專案(shm / radar / wave /"
        warn "ecdis / flag)會全部 exit 2。先補齊 tmux 再啟動比較有意義:"
        warn "  bash ${SCRIPT_DIR}/install_tmux_offline.sh"
        ;;
    esac
    if ask_yn "  部署完成後立即執行?（選 n 則下次開機由 nssms-boot 自動跑）[Y/n] " Y; then
      LAUNCH_DECISION="run"; ok "已排入:部署完成後會執行一次完整啟動流程。"
    else
      LAUNCH_STATUS="使用者略過"
      info "略過。下次開機 nssms-boot 會自動執行,或手動:bash $LAUNCHER"
    fi
  fi
}


stage_wheelhouse_and_venv() {
  if [ "${UNATTENDED_SKIP_VENV:-0}" -eq 1 ]; then
    warn "preflight 未通過，本輪不動 venv（見上方說明）。"
    return 0
  fi
  if [ ! -d "$WHEELHOUSE" ]; then
    err "wheelhouse 目錄不存在：$WHEELHOUSE"; exit 1
  fi
  WHL_COUNT=$(find "$WHEELHOUSE" -maxdepth 1 -name '*.whl' | wc -l | tr -d ' ')
  if [ "$WHL_COUNT" -eq 0 ]; then
    err "wheelhouse 內沒有任何 .whl 檔案"; exit 1
  fi
  ok "找到 $WHL_COUNT 個 wheel 檔案"

  # 建立 venv 改用 python3.10 -m virtualenv（與 radar / SHM 一致，不再依賴系統
  # python3-venv / ensurepip）。若目標直譯器尚未安裝 virtualenv，先以隨附的離線
  # 安裝腳本補齊（install_virtualenv_offline.sh + virtualenv_wheels/）。
  VENV_INSTALLER="${SCRIPT_DIR}/install_virtualenv_offline.sh"
  if "$PYTHON_BIN" -m virtualenv --version >/dev/null 2>&1; then
    ok "virtualenv 可用：$("$PYTHON_BIN" -m virtualenv --version 2>&1 | awk '{print $2}')"
  elif [ "$CHECK_ONLY" -eq 1 ]; then
    # --check-only 只驗證、不安裝；僅回報缺 virtualenv，實際部署時才會離線補齊。
    warn "$PYTHON_BIN 尚未安裝 virtualenv（--check-only 不進行安裝）。"
    warn "實際部署時將以 $VENV_INSTALLER 離線補齊。"
  else
    warn "$PYTHON_BIN 尚未安裝 virtualenv，將以隨附腳本離線安裝 ..."
    if [ ! -f "$VENV_INSTALLER" ]; then
      err "找不到離線安裝腳本：$VENV_INSTALLER"; exit 1
    fi
    # VENV_WHEELS_DIR 讓 profile 專屬的 virtualenv_wheels/ 生效（見 resolve_wheelhouse）；
    # 空字串時不設，維持安裝器自己找同層目錄的既有行為。
    if [ -n "$VENV_WHEELS" ]; then
      PYTHON_BIN="$PYTHON_BIN" VENV_WHEELS_DIR="$VENV_WHEELS" bash "$VENV_INSTALLER"
    else
      PYTHON_BIN="$PYTHON_BIN" bash "$VENV_INSTALLER"
    fi
    if ! "$PYTHON_BIN" -m virtualenv --version >/dev/null 2>&1; then
      err "virtualenv 離線安裝後，$PYTHON_BIN 仍無法使用（可能裝到了其他解譯器）。"
      err "請確認 $PYTHON_BIN 與 install_virtualenv_offline.sh 選用的解譯器一致。"
      exit 1
    fi
    ok "virtualenv 離線安裝完成並可用：$("$PYTHON_BIN" -m virtualenv --version 2>&1 | awk '{print $2}')"
  fi

  # --- 校驗 wheel 完整性 ------------------------------------------------------
  if [ "$SKIP_VERIFY" -eq 0 ] && [ -f "$MANIFEST" ]; then
    info "以 MANIFEST.txt 校驗 wheel sha256 ..."
    if ( cd "$WHEELHOUSE" && grep -E '^[0-9a-f]{64}  ' "$MANIFEST" | sha256sum -c --quiet ) 2>/dev/null; then
      ok "所有 wheel 檔案 sha256 校驗通過"
    else
      err "wheel 校驗失敗，檔案可能損毀或被竄改。可用 --skip-verify 強制略過。"; exit 1
    fi
  else
    warn "略過 wheel sha256 校驗"
  fi

  if [ "$CHECK_ONLY" -eq 1 ]; then
    ok "--check-only 完成：環境與 wheel 皆就緒，未執行安裝。"
    stage_deployment_state
    exit 0
  fi

  # --- 建立 / 沿用 venv ------------------------------------------------------
  VENV_PY="${VENV_DIR}/bin/python"
  if [ "$RECREATE" -eq 1 ] && [ -d "$VENV_DIR" ]; then
    warn "--recreate：移除既有 venv $VENV_DIR"
    rm -rf "$VENV_DIR"
  fi

  # 記住這個 venv 是不是本次才建立的:安裝失敗時只能收掉自己建的那一個(見下方 pip 失敗
  # 的處理)。沿用既有 venv 時它可能是上一次成功部署留下、正在跑服務的環境,不能碰。
  local venv_created=0
  if [ -x "$VENV_PY" ]; then
    ok "沿用既有 venv：$VENV_DIR"
  else
    info "建立專屬 venv（$PYTHON_BIN -m virtualenv，離線，含 pip）..."
    mkdir -p "$(dirname "$VENV_DIR")"
    "$PYTHON_BIN" -m virtualenv "$VENV_DIR"
    if [ ! -x "$VENV_PY" ]; then
      err "venv 建立失敗：找不到 $VENV_PY"; exit 1
    fi
    venv_created=1
    ok "venv 建立完成"
  fi
  info "venv pip 版本 : $("$VENV_PY" -m pip --version 2>/dev/null | awk '{print $2}')"

  # --- 執行離線安裝 ----------------------------------------------------------
  RUNTIME_PKGS=(paramiko bcrypt cryptography pynacl cffi pycparser invoke typing-extensions)
  TEST_PKGS=(pytest pytest-cov coverage pluggy iniconfig packaging pygments tomli exceptiongroup)
  # 只有舊平台才需要的標準庫 backport。dataclasses 是 3.7 才進標準庫,而
  # monitor/log_monitor.py、monitor/tui.py、run_selected_transfers.py、pack_upload.py
  # 都用 @dataclass —— Bionic 的 venv 是 3.6,少了它那四支人工工具一律
  # ModuleNotFoundError(在 Bionic 開發機 192.168.6.230 實測確認)。
  #
  # 與 TEST_PKGS 同樣走「wheelhouse 有才裝」而**不是**放進 RUNTIME_PKGS:Jammy 的
  # wheelhouse 刻意不放它(3.10 已內建,而 dataclasses==0.8 的 python_requires 是
  # >=3.6,<3.7,pip 在 3.10 上本來就會拒絕)。放進 RUNTIME_PKGS 會讓 preflight 在
  # Jammy 上把「正確地不存在」判成缺件。也刻意不受 --skip-tests 影響:那四支工具是
  # 給人用的,不屬於測試堆疊。
  BACKPORT_PKGS=(dataclasses)

  PKGS=("${RUNTIME_PKGS[@]}")
  local missing_backports=()
  for pkg in "${BACKPORT_PKGS[@]}"; do
    if wheelhouse_has "$pkg" "$WHEELHOUSE"; then
      PKGS+=("$pkg")
    else
      missing_backports+=("$pkg")
    fi
  done
  if [ "${#missing_backports[@]}" -gt 0 ]; then
    info "標準庫 backport: 本 profile 無 ${missing_backports[*]}（該版 Python 內建則屬正常）"
  else
    info "標準庫 backport: ${BACKPORT_PKGS[*]}（舊平台的 3.6 需要）"
  fi
  # 測試堆疊裝在**第二次** pip 呼叫,所以收在自己的陣列裡而不是併進 PKGS(理由見下方)。
  local test_pkgs=()
  if [ "$INSTALL_TESTS" -eq 1 ]; then
    # 執行期相依是**必須**的（preflight 的 wheel_compat.py 已經強制它們存在）；
    # 測試堆疊則按 wheelhouse 實際有什麼裝什麼。理由：同一份清單套到不同 Python 會有
    # 客觀上不存在的成員 —— 例如 exceptiongroup 的 backport 要 >=3.7，Bionic 的 py3.6
    # 沒有任何真版本（PyPI 上只有一個 0.0.0a0 佔位套件，還會把 trio 一串拖進來）。
    # 為此讓整個部署失敗是不對的：測試堆疊不是船上跑服務的必要條件。
    local skipped=()
    for pkg in "${TEST_PKGS[@]}"; do
      if wheelhouse_has "$pkg" "$WHEELHOUSE"; then
        test_pkgs+=("$pkg")
      else
        skipped+=("$pkg")
      fi
    done
    if [ "${#skipped[@]}" -gt 0 ]; then
      info "安裝範圍      : 執行期相依 + 測試堆疊（本 profile 缺 ${skipped[*]}，略過）"
      warn "此 profile 的 wheelhouse 沒有 ${skipped[*]}；health_check 的單元測試段會受限。"
    else
      info "安裝範圍      : 執行期相依 + 測試堆疊 (pytest；預設)"
    fi
  else
    info "安裝範圍      : 執行期相依 (paramiko 堆疊；--skip-tests)"
  fi

  # 為什麼拆成兩次 pip 呼叫,而不是把兩組名字併成一次:pip 的相依解析是全有全無的 ——
  # 任何一顆**間接**相依缺席,整批都不會裝,連 paramiko 都不會。而這兩組的份量完全不同:
  #
  #   執行期相依裝不起來 = 這條船沒有 OTA(唯一的程式碼下載路徑)  → 必須中止部署
  #   測試堆疊裝不起來   = 船上少了 pytest,health_check 少一段   → 不該中止部署
  #
  # WHA03 IPC-3 的首次部署就是被「併成一次」害的:Bionic 的 wheelhouse 少了
  # importlib-metadata(pytest 7.0.1 與 pluggy 1.0.0 在 python_version < "3.8" 的間接相依),
  #     ERROR: No matching distribution found for importlib-metadata>=0.12
  # 一行帶走整批,paramiko 一顆都沒裝到,而那之前 systemd / sudoers / tmux 都已經改完了。
  # 上面那道「wheelhouse 有才裝」的過濾看的是清單上的名字,看不見間接相依;真正擋得住
  # 這個形狀的是 tests/test_offline_deploy.py 的相依閉包測試(WheelhouseClosureTests),
  # 拆開安裝是第二道:就算閉包又破了,壞的也只會是測試堆疊。
  info "開始離線安裝到 venv（--no-index，不連外網）..."
  run_rc "$VENV_PY" -m pip install \
    --no-index \
    --find-links "$WHEELHOUSE" \
    --upgrade \
    "${PKGS[@]}"
  PIP_RC="$RC"
  if [ "$PIP_RC" -ne 0 ]; then
    # 這裡是全腳本最需要「說清楚」的失敗:階段 A 已經動過機器(systemd / sudoers / tmux),
    # 而這一步沒完成。原本只印一行 exit code 就結束,操作者看到的是「安裝突然跳出」。
    err "pip 安裝失敗（exit=$PIP_RC）—— 執行期相依沒有裝完,部署到此為止。"
    err "wheelhouse：$WHEELHOUSE"
    err "缺哪一顆寫在上面 pip 的最後幾行;那通常是**間接**相依(安裝清單上沒有它的名字)。"
    err "補齊該 profile 的 wheelhouse(連同 MANIFEST.txt)後重跑本腳本即可 ——"
    err "階段 A 已完成的設定會被沿用,不需要從頭來過。"
    if [ "$venv_created" -eq 1 ]; then
      rm -rf "$VENV_DIR"
      warn "已移除本次建立的半成品 venv：$VENV_DIR"
      warn "留著它比沒有更危險:script/run_sftp_self_update.sh 只檢查 bin/python 在不在,"
      warn "「venv 在、paramiko 不在」會通過那道守門,拖到 OTA 當下才 ImportError。"
    fi
    exit "$PIP_RC"
  fi
  ok "執行期相依安裝完成"

  if [ "${#test_pkgs[@]}" -gt 0 ]; then
    info "安裝測試堆疊（失敗不中止部署）..."
    run_rc "$VENV_PY" -m pip install \
      --no-index \
      --find-links "$WHEELHOUSE" \
      --upgrade \
      "${test_pkgs[@]}"
    if [ "$RC" -ne 0 ]; then
      warn "測試堆疊安裝失敗（exit=$RC）；執行期相依已就緒,部署繼續。"
      warn "後果只有一個:health_check 的單元測試段跑不了。補齊 wheelhouse 後重跑即可。"
    else
      ok "測試堆疊安裝完成"
    fi
  fi
  ok "套件安裝完成"

  # --- 安裝後驗證 ------------------------------------------------------------
  info "在 venv 內驗證關鍵套件可正常匯入 ..."
  # 以下到 PY 為止刻意不縮排:heredoc 的終止符不允許有前導空白,而中間是 Python 程式
  # —— 跟著函式縮排就是不同的程式(IndentationError)。請不要「順手對齊」它。
  "$VENV_PY" - <<'PY'
import importlib, sys
mods = ["paramiko", "cryptography", "nacl", "bcrypt", "cffi"]
fail = False
for m in mods:
    try:
        mod = importlib.import_module(m)
        v = getattr(mod, "__version__", "?")
        print(f"  [ OK ] {m:<14} {v}")
    except Exception as e:  # noqa
        print(f"  [FAIL] {m:<14} {e}")
        fail = True
sys.exit(1 if fail else 0)
PY
  ok "匯入驗證通過"

  echo "-----------------------------------------------------------"
  ok "離線部署完成！專屬 venv：$VENV_DIR"
}

# systemd 設定的互動（含 sudoers 密碼）必須在階段 A 完成，但 shipboard upload 的
# ExecStart 依賴階段 B 才建立的專屬 venv。venv 完成後無提示地再同步一次 timer：讓該 unit
# 在首次部署也以完整環境收尾，並由 install_timers 清除 bootstrap 期間可能留下的 failed latch。
stage_finalize_venv_dependent_units() {
  case "${SCHED_STATUS:-}" in
    已啟用|部分完成*) ;;
    *) return 0 ;;
  esac
  [ -f "${TIMERS_INSTALLER:-}" ] || return 0

  echo ""
  info "專屬 venv 已完成，重新同步依賴 venv 的 timer 狀態 ..."
  run_rc bash "$TIMERS_INSTALLER"
  if [ "$RC" -eq 0 ]; then
    ok "venv 相依 timer 已完成最終同步。"
    SCHED_STATUS="已啟用"
  else
    warn "venv 完成後重同步 timer 仍有項目失敗（exit=$RC）。"
    SCHED_STATUS="部分完成（venv 後重試 exit=$RC）"
  fi
}

# --- 執行完整啟動流程（決定已在前面收集，這裡只執行） ----------------------
# 刻意放在 venv 之後:update_booster 的 SFTP 下載要用 sftp_transfer 的 venv。
# 也刻意放在健康檢查**之前**:服務起來之後,那份巡檢才第一次真的有意義
#(否則 tmux 段永遠是「預期 session 不存在」,報告等於白給)。
# 這裡不再詢問任何事 —— 所有互動都集中在前面,這之後全程無人干預。
stage_launch_exec() {
  if [ "$LAUNCH_DECISION" = "run" ]; then
    echo ""
    echo "── 執行完整啟動流程（reboot_launcher.sh）──"
    run_rc bash "$LAUNCHER"
    LAUNCH_RC="$RC"
    if [ "$LAUNCH_RC" -eq 0 ]; then
      ok "啟動流程完成（所有項目成功）。"
      LAUNCH_STATUS="已完成"
    else
      # 啟動器對個別項目失敗是「記錄並繼續」,所以非 0 代表有項目失敗而非整體中止。
      warn "啟動流程有項目失敗（exit=$LAUNCH_RC）。詳見上方總結與"
      warn "  ${SHARE_DIR}/scheduler/logs/launcher.log"
      LAUNCH_STATUS="有項目失敗（exit=$LAUNCH_RC）"
    fi
  fi
}

# --- 部署後自動健康檢查 ----------------------------------------------------
stage_health_check() {
  HEALTH_RC=0
  if [ "$UNATTENDED" -eq 1 ]; then
    # health_check.py 會跑 pytest 與一次真正的 SFTP 連線測試 —— 對每天一次的排程太重，
    # 而且它檢查的是「sftp_transfer 這個專案跑不跑得動」，與「有沒有東西沒裝」無關。
    # 要看那個的是下一段的 automation_health_check。
    info "--unattended：略過 health_check.py（見上）。"
  elif [ "$RUN_HEALTH" -eq 1 ]; then
    if [ -f "$SCRIPT_DIR/health_check.py" ]; then
      echo ""
      info "自動執行健康檢查（能力測試 + SFTP 連線 + 健康報告）..."
      echo "==========================================================="
      # 未安裝測試堆疊（--skip-tests）時，轉傳 --skip-tests 讓 health_check 直接略過
      # 單元測試那一項（記 INFO 而非 WARN）。預設有裝 pytest 時則實際跑測試。
      HEALTH_ARGS=()
      [ "$INSTALL_TESTS" -eq 0 ] && HEALTH_ARGS+=(--skip-tests)
      run_rc "$VENV_PY" "$SCRIPT_DIR/health_check.py" "${HEALTH_ARGS[@]}"
      HEALTH_RC="$RC"
      echo "==========================================================="
      if [ "$HEALTH_RC" -eq 0 ]; then
        ok "健康檢查結果：HEALTHY"
      else
        warn "健康檢查發現問題（exit=$HEALTH_RC），請檢視上方報告。"
      fi
    else
      warn "找不到 health_check.py，略過自動健康檢查。"
    fi
  else
    info "已指定 --no-health-check，略過能力健康檢查。"
  fi
}

# --- 隱性自動化存活巡檢 ----------------------------------------------------
# 放在部署流程最後，以實際 systemd 狀態驗證：user manager / linger / unit /
# timer / sudoers / heartbeat / tmux。使用 --compact --fail-on-warn，部署畫面
# 只顯示 WARN/FAIL 與總結；完整明細仍寫入 deploy/logs/automation_health_report_<時間>.md。
# wave 尚未提供時由巡檢器列為 SKIP，不影響整體健康。
stage_automation_check() {
  AUTOMATION_CHECKER="${SCRIPT_DIR}/automation_health_check.py"
  AUTOMATION_RC=0
  AUTOMATION_STATUS="未執行"
  if [ "$RUN_HEALTH" -eq 1 ]; then
    echo ""
    info "執行隱性自動化存活巡檢（compact）..."
    if [ -f "$AUTOMATION_CHECKER" ]; then
      # 無人模式加 --no-report:每天一份 Markdown 報告會無止境累積，而結果本來就進了
      # transcript(那份有清理規則、也會被 fleet log 收上岸)。
      AUTOMATION_ARGS=(--compact --fail-on-warn)
      [ "$UNATTENDED" -eq 1 ] && AUTOMATION_ARGS+=(--no-report)
      run_rc "$PYTHON_BIN" "$AUTOMATION_CHECKER" "${AUTOMATION_ARGS[@]}"
      AUTOMATION_RC="$RC"
      case "$AUTOMATION_RC" in
        0)
          ok "自動化存活巡檢：HEALTHY"
          AUTOMATION_STATUS="HEALTHY"
          ;;
        1)
          warn "自動化存活巡檢：UNHEALTHY（有 FAIL；請查看上方與 Markdown 報告）"
          AUTOMATION_STATUS="UNHEALTHY（exit=1）"
          ;;
        2)
          warn "自動化存活巡檢：DEGRADED（有 WARN；請查看上方與 Markdown 報告）"
          AUTOMATION_STATUS="DEGRADED（exit=2）"
          ;;
        *)
          warn "自動化存活巡檢未預期結束（exit=$AUTOMATION_RC）"
          AUTOMATION_STATUS="執行異常（exit=$AUTOMATION_RC）"
          ;;
      esac
    else
      warn "找不到 $AUTOMATION_CHECKER，略過自動化存活巡檢。"
      AUTOMATION_RC=127
      AUTOMATION_STATUS="略過（找不到巡檢腳本）"
    fi
  else
    info "已指定 --no-health-check，略過自動化存活巡檢。"
    AUTOMATION_STATUS="略過（--no-health-check）"
  fi
}

print_verification() {  # 兩條收尾路徑都要印的驗證指令
  echo "    tmux ls                                     # 應列出本角色該有的 session"
  echo "    tail -f ${SHARE_DIR}/scheduler/logs/launcher.log       # 開機做了什麼"
  echo "    tail -f ${SHARE_DIR}/scheduler/failover/logs/heartbeat.log"
  echo "    ${PYTHON_BIN} ${AUTOMATION_CHECKER}"
}
print_docker_reboot_warning() {  # 剛加入 docker 群組時,重開機不是建議而是必要
  case "$DOCKER_GROUP_STATUS" in
    已加入*)
      echo ""
      warn "  本次剛把 $(id -un) 加進 docker 群組,而群組變更只對**新** session 生效。"
      warn "  所以這一輪請務必重開機 —— 不重開機的話 systemd user manager 仍是舊的群組,"
      warn "  web 平台(start_web_docker.sh)會因權限不足而起不來。"
      ;;
  esac
}

stage_summary() {
  echo ""
  echo "── 部署總結 ──"
  # 首次部署最容易搞錯的就是「這台裝成 IPC-1 還是 IPC-2」,而它決定了會啟動哪些服務。
  # 直接印出啟動器實際會採用的有效角色,一眼可見。
  #（DEPLOY_ROLE / DEPLOY_VSL_UPPER 在身分檔定案後就算好了,見上方「由身分檔推導」段。）
  printf "  本機有效角色    ：%s\n" "$DEPLOY_ROLE"
  printf "  booster 版本    ：%s\n" "$BOOSTER_VERSIONS"
  printf "  booster 完整性  ：%s\n" "$BOOSTER_INTEGRITY_STATUS"
  printf "  開機自動執行設定：%s\n" "$AUTOSTART_STATUS"
  printf "  週期排程 timer   ：%s\n" "$SCHED_STATUS"
  printf "  常駐服務        ：%s\n" "$SERVICES_STATUS"
  printf "  clink_* 遷移    ：%s\n" "$MIGRATE_STATUS"
  printf "  docker 群組      ：%s\n" "$DOCKER_GROUP_STATUS"
  printf "  sudo 白名單      ：%s\n" "$SUDOERS_STATUS"
  printf "  資料碟掛載授權  ：%s\n" "$MOUNT_POLICY_STATUS"
  printf "  GDM 自動登入    ：%s\n" "$GDM_AUTOLOGIN_STATUS"
  printf "  tmux            ：%s\n" "$TMUX_STATUS"
  printf "  apt 依賴修復    ：%s\n" "$APT_REPAIR_STATUS"
  printf "  TeamViewer 更新 ：%s\n" "$TEAMVIEWER_STATUS"
  printf "  GNOME tracker   ：%s\n" "$TRACKER_STATUS"
  printf "  ffmpeg          ：%s\n" "$FFMPEG_STATUS"
  printf "  舊系統殘留      ：%s\n" "$LEGACY_IPC3_STATUS"
  printf "  照片同步金鑰    ：%s\n" "$SSH_KEY_STATUS"
  [ "$RUN_HEALTH" -eq 1 ] && printf "  健康檢查        ：%s\n" \
    "$( [ "$HEALTH_RC" -eq 0 ] && echo HEALTHY || echo "有問題（exit=$HEALTH_RC）" )"
  printf "  完整啟動流程    ：%s\n" "$LAUNCH_STATUS"
  printf "  自動化存活巡檢  ：%s\n" "$AUTOMATION_STATUS"

  echo ""
  # 這一段的文案取決於啟動流程到底跑了沒。原本無條件印「⚠ 尚未完成:服務還沒有啟動」+
  # 「接下來請二選一」,那是 4647125 把啟動流程納進本腳本**之前**的事實 —— 之後就變成
  # 總結上一行剛寫「完整啟動流程:已完成」,下一段卻叫操作者去把服務啟動起來。
  case "$LAUNCH_STATUS" in
    已完成|有項目失敗*)
      if [ "$LAUNCH_STATUS" = "已完成" ]; then
        echo "── 部署完成:服務已啟動 ──"
        echo "  已依角色 $DEPLOY_ROLE 走完 update+env+run,本角色該有的服務應該都在跑了。"
      else
        echo "── ⚠ 部署完成,但啟動流程有項目失敗 ──"
        echo "  已依角色 $DEPLOY_ROLE 嘗試套用 update+env+run,有項目未成功。"
        echo "  啟動器對個別項目是「記錄並繼續」,所以其餘服務仍可能正常運作 —— 先看是哪一項:"
        echo "    tail -50 ${SHARE_DIR}/scheduler/logs/launcher.log"
      fi
      echo ""
      echo "  請驗證:"
      print_verification
      echo ""
      echo "  建議仍在方便時重開機一次,完整走過真實開機路徑(nssms-boot → reboot_launcher):"
      echo "    sudo reboot"
      print_docker_reboot_warning
      ;;
    *)
      echo "── ⚠ 尚未完成:服務還沒有啟動 ──"
      # 沒跑啟動流程時,本腳本就只做了「一次性人工設定」:身分、systemd 骨架、sudoers、
      # sftp_transfer 的 venv。各專案的程式碼、環境安裝與服務啟動,全部由第一次開機的
      #   nssms-boot → reboot_launcher.sh → update_booster.sh(OTA)→ 依角色全相位套用
      # 完成。不講清楚的話,操作者看到上面一排「已啟用」會以為部署完成了。
      echo "  本次只做了一次性設定(身分 / systemd / sudoers / sftp_transfer venv)。"
      echo "  各專案的程式碼、環境與服務由第一次開機流程完成:"
      echo "    nssms-boot → reboot_launcher.sh → update_booster.sh(SFTP 拉最新程式碼)"
      echo "                                    → 依角色 $DEPLOY_ROLE 套用 update+env+run"
      echo ""
      echo "  所以接下來請二選一:"
      echo "    sudo reboot                                # 建議:完整走一次真實開機流程"
      echo "    systemctl --user start nssms-boot          # 或立即手動觸發一次(不重開機)"
      print_docker_reboot_warning
      echo ""
      echo "  想先確認會做什麼(不執行任何動作):"
      echo "    bash ${SHARE_DIR}/scheduler/reboot_launcher.sh --dry-run"
      echo ""
      echo "  啟動後的驗證:"
      print_verification
      ;;
  esac
  if [ "${DEPLOY_VSL_UPPER:-}" = "CLINK" ]; then
    echo ""
    warn "  本機 vsl_name=CLINK(開發機):update_booster 會刻意略過整個 OTA,"
    warn "  所以程式碼**不會**自動下載,需人工放置或 rsync。"
  fi
  echo ""
  echo "啟用 venv："
  echo "  source \"$VENV_DIR/bin/activate\""
  echo ""
  echo "以此 venv 執行工具（不啟用也可以直接用絕對路徑）："
  echo "  \"$VENV_PY\" \"$PROJECT_DIR/main.py\" --cli"
  echo ""
  echo "如需單獨再跑一次健康檢查："
  echo "  \"$VENV_PY\" \"$SCRIPT_DIR/health_check.py\""
  echo ""
  echo "如需單獨再跑一次自動化存活巡檢："
  echo "  \"$PYTHON_BIN\" \"$AUTOMATION_CHECKER\""
  # 印在總結最後：船上要回報問題時，這是唯一需要寄回岸上的檔案（兩份 Markdown 報告
  # 只有結果，這一份有過程）。
  if [ -n "$TRANSCRIPT" ]; then
    echo ""
    echo "本次部署的完整終端記錄（含以上全部輸出）："
    echo "  $TRANSCRIPT"
  fi
  echo "==========================================================="
}

# --- --unattended 的精簡總結 ----------------------------------------------
# 為什麼不重用 stage_summary:那一份是寫給「剛部署完、人還站在機器前」的操作者看的，
# 有一整段「接下來請重開機並驗證」的指引。每天跑一次的排程沒有那個人，而 transcript
# 會被 fleet log 收上岸 —— 岸上要的是「今天補了什麼、還缺什麼」，不是操作指引。
stage_summary_unattended() {
  echo ""
  echo "──────── 每日補裝結果（--unattended）────────"
  printf "  booster 版本    ：%s\n" "${BOOSTER_VERSIONS:-未讀取}"
  printf "  booster 完整性  ：%s\n" "${BOOSTER_INTEGRITY_STATUS:-未執行}"
  printf "  開機自動執行    ：%s\n" "${AUTOSTART_STATUS:-未執行}"
  printf "  週期排程 timer  ：%s\n" "${SCHED_STATUS:-未執行}"
  printf "  sudo 白名單     ：%s\n" "${SUDOERS_STATUS:-未執行}"
  printf "  常駐服務        ：%s\n" "${SERVICES_STATUS:-未執行}"
  printf "  clink_* 遷移    ：%s\n" "${MIGRATE_STATUS:-未執行}"
  printf "  docker 群組     ：%s\n" "${DOCKER_GROUP_STATUS:-未執行}"
  printf "  資料碟掛載授權  ：%s\n" "${MOUNT_POLICY_STATUS:-未執行}"
  printf "  GDM 自動登入    ：%s\n" "${GDM_AUTOLOGIN_STATUS:-未執行}"
  printf "  tmux            ：%s\n" "${TMUX_STATUS:-未執行}"
  printf "  apt 依賴修復    ：%s\n" "${APT_REPAIR_STATUS:-未執行}"
  printf "  TeamViewer 更新 ：%s\n" "${TEAMVIEWER_STATUS:-未執行}"
  printf "  GNOME tracker   ：%s\n" "${TRACKER_STATUS:-未執行}"
  printf "  ffmpeg          ：%s\n" "${FFMPEG_STATUS:-未執行}"
  printf "  舊系統殘留      ：%s\n" "${LEGACY_IPC3_STATUS:-未執行}"
  printf "  舷梯截圖        ：%s\n" "${GANGWAY_STATUS:-未執行}"
  printf "  照片同步金鑰    ：%s\n" "${SSH_KEY_STATUS:-未執行}"
  echo "──────────────────────────────"
  if [ "$UNATTENDED_FAIL" -gt 0 ]; then
    err "本次有 $UNATTENDED_FAIL 項失敗（做了但沒成）—— 離開碼 1，unit 會被標成 failed。"
  elif [ "$UNATTENDED_BLOCKED" -gt 0 ]; then
    warn "本次有 $UNATTENDED_BLOCKED 項因為拿不到 sudo 而沒做 —— 離開碼 3。"
    warn "這台機器無法自行補裝需要 root 的設定;要修的是密碼檔，不是安裝器。"
  else
    ok "本次沒有失敗、也沒有被擋下的項目。"
  fi
  [ -n "${TRANSCRIPT:-}" ] && info "完整記錄：$TRANSCRIPT"
  return 0
}

# --- 交船狀態（--check-only 與正式部署收尾共用）----------------------------
# 【為什麼要獨立這一段,而不是把兩行塞進部署總結】部署總結回答的是「這次跑了什麼」——
# 每一欄都是本次執行的動作結果(已安裝 / 使用者略過 / 失敗)。這一段回答的是另一個問題:
# **這台機器現在是什麼狀態,以及哪些事現在還答不出來。**
#
# 【部署當下量到的東西會系統性地騙你 —— 這是本段存在的全部理由】
#   * 資料碟:收尾的完整啟動流程會呼叫 reboot_launcher.sh 的 mount_nvme(),而此刻操作者
#     **正登入著圖形桌面**,polkit 的 allow_active 路徑直接放行 → 碟掛得起來、findmnt 有
#     東西。一台每次開機都掛不上的機器,在部署當下看起來完全正常。而且 mount-system 是
#     auth_admin_**keep**:人輸過一次密碼後,同一個 session 問都是 rc=0,那個留存不跨重開機。
#   * 自動登入:改動要下次 GDM 啟動才生效,而此刻已經有一個 session(操作者自己的)——
#     「有開」和「沒開」的機器在 loginctl 上長得一模一樣。
#
# 所以這一段把事實分成兩欄:**現在就能斷言的(設定層)** 與 **只有重開機才知道的(行為層)**,
# 並且絕不把後者說成前者。設定層之所以可信,是因為判決委派給
# scheduler/tool/nvme-mount-probe(它以 root 跑時改用 runuser、以目標使用者且無 session 的
# 處境評估 pkcheck,那才等同開機處境),以及 install_gdm_autologin.sh --status(它讀的就是
# GDM 真正會解析的那個值)。這裡**不重寫第二份判定** —— 兩份遲早漂移,而漂移那天沒人看得出來。
stage_deployment_state() {
  local sched="${SHARE_DIR}/scheduler"
  local mp="$sched/install_udisks_mount_policy.sh"
  local ga="$sched/install_gdm_autologin.sh"
  local snap="$sched/logs/nvme_mount_probe.log"

  echo ""
  echo "── 交船狀態 ──"
  echo ""
  echo "【現在就能斷言】設定層 —— 這一刻讀得到的事實"

  # 資料碟掛載授權。--status 需要 root 才讀得到 50-local.d;讀不到時它回 6「無從判定」
  # 而不是「沒安裝」——「看不到」不等於「沒有」,那是事故報告 §7 一再犯的錯。
  if [ ! -f "$mp" ]; then
    printf "  資料碟掛載授權    ：%s\n" "**無從判定**（這個離線包沒有 install_udisks_mount_policy.sh）"
  else
    if sudo -n true 2>/dev/null; then run_rc sudo -n bash "$mp" --status >/dev/null 2>&1
    else                              run_rc bash "$mp" --status >/dev/null 2>&1; fi
    case "$RC" in
      0) printf "  資料碟掛載授權    ：%s\n" "已就緒（$(id -un) 可無人值守掛載）" ;;
      4) printf "  資料碟掛載授權    ：%s\n" "**前提不成立**（polkit 0.106+ 或帳號問題）—— 跑 --status 看原因" ;;
      6) printf "  資料碟掛載授權    ：%s\n" "**無從判定**（讀不到 50-local.d,需 root）—— 不代表沒裝" ;;
      *) printf "  資料碟掛載授權    ：%s\n" "**尚未就緒** —— 這台的碟仍依賴開機那一刻有圖形登入" ;;
    esac
  fi

  # GDM 自動登入。custom.conf 是 0644,不需要 root。
  if [ ! -f "$ga" ]; then
    printf "  GDM 自動登入      ：%s\n" "**無從判定**（這個離線包沒有 install_gdm_autologin.sh）"
  else
    run_rc bash "$ga" --status >/dev/null 2>&1
    case "$RC" in
      0) printf "  GDM 自動登入      ：%s\n" "已開啟" ;;
      4) printf "  GDM 自動登入      ：%s\n" "**前提不成立**（不是 GDM,或設定檔異常）" ;;
      6) printf "  GDM 自動登入      ：%s\n" "**無從判定**（讀不到 custom.conf）" ;;
      *) printf "  GDM 自動登入      ：%s\n" "**沒有開** —— 全船隊都該是開的,這通常是安裝失誤" ;;
    esac
  fi

  echo ""
  echo "【要重開機才知道】行為層 —— **部署當下量不到,量到的會騙你**（理由見本段原始碼註解）"

  # 【開機快照的關鍵不是「有沒有」,是「它是誰寫的」】mount_nvme() 在 boot / reconcile /
  # warm-only 三種模式都會呼叫探針,而快照**自己標記了模式與開機後經過秒數**
  # (「──── <時間> nvme-snapshot (boot-before) ────」「開機後經過 N 秒」)。
  # 只有 boot-* 的那一份才是開機證據:warm-only 與 reconcile 是在有人登入著的時候跑的,
  # 它們的 rc=0 帶著跟部署當下一模一樣的假陽性。用檔案 mtime 判斷會直接踩進這個坑 ——
  # 一份六天前開機、昨晚 warm 跑出來的快照,mtime 比開機時間新,看起來像「本次開機」。
  if [ ! -r "$snap" ]; then
    printf "  開機時碟掛上了嗎  ：%s\n" "**還沒有任何開機量測** —— 重開機後才會有"
  else
    local blk tag up
    blk="$(awk '/nvme-snapshot \(/ {buf=""} {buf=buf $0 "\n"} END {printf "%s", buf}' "$snap")"
    tag="$(printf '%s' "$blk" | sed -n 's/.*nvme-snapshot (\([^)]*\)).*/\1/p' | head -1)"
    up="$(printf '%s'  "$blk" | sed -n 's/^ *開機後經過 *\([0-9]*\).*/\1/p' | head -1)"
    case "${tag:-?}" in
      boot-*)
        if [ -n "$up" ] && [ "$up" -gt 900 ] 2>/dev/null; then
          printf "  開機時碟掛上了嗎  ：%s\n" "最後一份是 boot 快照,但寫在開機後 $up 秒 —— 存疑,請重開機再看"
        else
          printf "  開機時碟掛上了嗎  ：%s\n" "**這是開機證據**（$tag,開機後 ${up:-?} 秒）"
        fi
        printf '%s' "$blk" | grep -E '^ *(polkit 判決|findmnt)' | sed 's/^ */      /'
        ;;
      *)
        printf "  開機時碟掛上了嗎  ：%s\n" "**還不知道** —— 最後一份快照是 ${tag:-未知模式},不是開機時寫的"
        echo   "                      （warm-only / reconcile 是在有人登入著的時候跑的,它的 rc=0"
        echo   "                        帶著跟部署當下一模一樣的假陽性。只有 boot-* 那份算數。）"
        ;;
    esac
  fi
  printf "  使用者的 X display：%s\n" "**只有下次開機後才算數** —— 現在這個 session 是人手動登入的,"
  echo   "                      在「有開」和「沒開」自動登入的機器上長得一模一樣。"

  echo ""
  echo "  重開機後用這一行拿到行為層的答案（兩項一次）:"
  echo "    bash ${SHARE_DIR}/sftp_transfer/deploy/deploy_offline.sh --check-only"

  # 【擴充範圍由操作者決定,而且只在 --check-only 問】正式部署的收尾在「不再需要輸入」
  # 之後,操作者可能已經離開終端機 —— 在那裡問問題會讓他回來才發現卡著。
  if [ "$CHECK_ONLY" -eq 1 ] && [ -t 0 ]; then
    echo ""
    if ask_yn "  要不要一併跑完整狀態面板（專案 / systemd 單元 / 版本 / 整體）？[Y/n] " Y; then
      echo ""
      # 委派給 scheduler 的 dashboard --once:它是唯讀契約(不接受任何動作參數),而且判定
      # 住在 probes/ —— 在這裡自己判一次專案死活,等於複製一份會腐爛的判定邏輯。
      if [ -d "$sched/dashboard" ]; then
        # 換目錄關在子 shell 裡(dashboard 要以 scheduler 為 cwd 才 import 得到),離開碼
        # 靠 || 帶出來 —— run_rc 設的 RC 留在子 shell 裡,外面讀不到。
        local dash_rc=0
        ( cd "$sched" && timeout 120 python3 -m dashboard.dashboard --once ) || dash_rc=$?
        [ "$dash_rc" -ne 0 ] && warn "狀態面板回 $dash_rc（它是唯讀的,失敗不影響本機狀態）。"
      else
        warn "找不到 $sched/dashboard —— 這個離線包沒帶狀態面板。"
      fi
    fi
  fi
  echo ""
}

# --- 主流程 ----------------------------------------------------------------
# 這個函式就是檔頭那份 A/B/C 大綱本身。原本它是一支 1100 行的直線腳本，流程只存在於
# 檔頭的註解裡 —— 而註解會漂移（A4~A7 的編號就漂過一次），main() 不會跟自己漂移。
#
# 定義順序刻意等於呼叫順序：scheduler/tests/test_first_deploy.sh 用「某句註解的行號
# 先後」來守幾條順序不變式（venv → 啟動 → 巡檢、遷移 → install_services），那些斷言
# 看的是文字位置，所以搬動段落時文字順序必須跟著執行順序。
main() {
  parse_args "$@"
  start_transcript                   # 刻意在 parse_args 之後：--help 與參數錯誤不留檔
  banner_and_preflight

  # ---- 階段 A：一次性人工設定（所有需要輸入的東西都在這一段）----
  # 密碼檔(若有)在最前面就驗完:它決定後面那幾步要不要停下來問人。放這裡也讓「密碼
  # 錯了」在任何系統變更之前就被說出來，而不是改到一半才卡住。
  sudo_auth_setup
  ssh_auth_setup
  # 沒有密碼檔時 sudo_auth_setup 是刻意安靜的（多數機器仍人工部署）。但在無人模式下，
  # 「安靜」等於這台船每天空轉而沒有人知道 —— 而 transcript 不會上岸，離開碼是唯一的
  # 訊號。所以這裡把它講明白，並由收尾的 exit 3 讓 systemd 標成 failed。
  if [ "$UNATTENDED" -eq 1 ] && [ -z "${SUDO_ASKPASS:-}" ]; then
    warn "════ 沒有可用的 sudo 密碼檔 —— 需要 root 的項目本輪全部補不了 ════"
    warn "放一份 $FLEET_SUDO_PASS_FILE（隨 OTA 散佈）或 $LOCAL_SUDO_PASS_FILE 即可。"
  fi
  announce_check_only
  stage_vessel_info                  # A1 身分檔（含殘留接管旗標的判讀）
  compute_identity                   # 由身分檔推導 DEPLOY_ROLE / DEPLOY_VSL_UPPER
  stage_booster_integrity            # A1b sftp_transfer / scheduler 對照 VERSION.stamp.json（唯讀）
  stage_legacy_failover_state        #    舊格式接管狀態檔
  stage_autostart                    # A2 nssms-boot.service + linger
  stage_clink_migration              # A3 舊 clink_* —— **必須早於 A7，否則撞 port**
  stage_docker_group                 # A4 docker 群組（web 平台開機自啟的前提）
  stage_unattended_boot              # A4b 無人值守開機的兩個前提（掛載授權 / 自動登入）
  stage_scheduler_units              # A5/A6/A7 timer + sudoers + 常駐服務
  stage_tmux                         # A8 tmux 離線補齊 —— **必須早於 A10**（見該函式）
  stage_apt_repair                   # A8a apt 依賴修復(依船策略;scheduler/install_apt_repair.sh)—— 必須早於 A8b
  stage_teamviewer                   # A8b TeamViewer 更新（依船策略;scheduler/install_teamviewer.sh）
  stage_gnome_tracker                # A8c 停用 GNOME tracker（依船策略;scheduler/install_gnome_tracker_off.sh）
  stage_ffmpeg                       # A8d 靜態 ffmpeg 到 /usr/local/bin（radar 長錄影;deploy/install_ffmpeg_offline.sh）
  stage_legacy_ipc3                  # A8e 18.04 IPC-3 的舊 crontab / 舊 WH_system（scheduler/cleanup_legacy_ipc3.sh）
  stage_ssh_key                      # A9 照片同步的 SSH 金鑰（僅實體 IPC-2）
  stage_launch_decision              # A10 只收集決定，執行在階段 C

  echo ""
  info "以下不再需要任何輸入,可以離開終端機。"
  # 這行宣告從此變成可執行的約束:之後任何提示都會讓 ask_yn 當場中止（見它的註解）。
  # 原本這條不變式只靠 scheduler/tests/test_first_deploy.sh 比對「檔案裡最後一個讀取提示
  # 的行號」來守,那是文字層面的近似;提示全部改走 ask_yn 之後行號已經守不住,改由執行期把關。
  # 【--check-only 不宣告這件事】它沒有 venv 那段無人干預的長流程,操作者本來就在鍵盤前;
  # 而交船狀態那一段要問他「要不要一併跑完整狀態面板」。宣告了就會被 ask_yn 當場擋下。
  [ "$CHECK_ONLY" -eq 1 ] || NO_MORE_INPUT=1
  # 密碼檔的任務到此為止:後面只剩 `sudo -n` 的唯讀探測，而階段 C 會拉起長命的服務 ——
  # 不該讓它們繼承 SUDO_ASKPASS 或那個被 export 的 sudo 函式。
  sudo_auth_teardown

  # ---- 階段 B：sftp_transfer 專屬 venv（離線、無人干預）----
  stage_wheelhouse_and_venv
  stage_finalize_venv_dependent_units

  # ---- 階段 C：完整啟動流程與驗證（無人干預）----
  stage_launch_exec                  # 刻意在 venv 之後（SFTP 下載要用它）
  stage_health_check                 # 也刻意在啟動之後（否則巡檢的 tmux 段沒有意義）
  stage_automation_check

  if [ "$UNATTENDED" -eq 1 ]; then
    stage_gangway_snapshot           # IPC-3 一次性舷梯截圖 —— 刻意排在最後（見該函式）
    stage_summary_unattended
    # 離開碼是這支 timer 唯一能讓岸上「不必讀 log 就知道出事」的管道 —— transcript
    # 不上岸、journald 重開機就清空，所以這裡刻意**不**比照正式部署固定回 0。
    #   0  全部就緒或已補齊
    #   1  有項目做了但失敗（要修那支安裝器）
    #   3  有項目因為拿不到 sudo 而沒做（要修密碼檔）
    # 非 0 會讓 systemd 把 unit 標成 failed，而 automation_health_check 的
    # check_failed_units 會把它撿起來。
    [ "$UNATTENDED_FAIL" -eq 0 ] || exit 1
    [ "$UNATTENDED_BLOCKED" -eq 0 ] || exit 3
    exit 0
  fi

  stage_summary
  stage_deployment_state             # 這次跑了什麼(總結)之外,這台現在是什麼狀態

  # 部署本身成功即回傳 0；健康檢查結果另以訊息呈現，不影響部署離開碼。
  exit 0
}

main "$@"
