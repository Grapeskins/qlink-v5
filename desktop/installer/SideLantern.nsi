Unicode true
RequestExecutionLevel admin

!include "MUI2.nsh"
!include "LogicLib.nsh"
!include "Sections.nsh"
!include "x64.nsh"
!include "${PAYLOAD_CLEANUP}"

Name "QLink"
OutFile "${SETUP_EXE}"
InstallDir "$PROGRAMFILES64\QLink"
VIProductVersion "${VERSION_NUMBER}"
VIAddVersionKey /LANG=2052 "ProductName" "QLink"
VIAddVersionKey /LANG=2052 "ProductVersion" "${PRODUCT_VERSION}"
VIAddVersionKey /LANG=2052 "FileVersion" "${PRODUCT_VERSION}"
VIAddVersionKey /LANG=2052 "FileDescription" "QLink Windows 安装程序"
SetCompressor /SOLID lzma

Var InstallMutex
Var SetupHelper
Var IsUpgrade
Var ExistingInstallDir
Var IsLegacyMigration
Var LegacyInstallDir
Var DirectoryPageText
!define UNINSTALL_KEY "SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\QLink"
!define LEGACY_UNINSTALL_KEY "SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\SideLantern"
!define SETUP_KEY "SOFTWARE\QLink"
!define LEGACY_SETUP_KEY "SOFTWARE\SideLantern"
!define MUI_CUSTOMFUNCTION_ABORT CleanSetupHelper
!define MUI_ICON "${APP_ICON}"
!define MUI_UNICON "${APP_ICON}"

!define MUI_DIRECTORYPAGE_TEXT_TOP "$DirectoryPageText"
!define MUI_PAGE_CUSTOMFUNCTION_SHOW DirectoryPageShow
!define MUI_PAGE_CUSTOMFUNCTION_LEAVE VerifyDirectory
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_COMPONENTS
!insertmacro MUI_PAGE_INSTFILES
!define MUI_FINISHPAGE_RUN
!define MUI_FINISHPAGE_RUN_TEXT "启动 QLink"
!define MUI_FINISHPAGE_RUN_FUNCTION LaunchQLink
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "SimpChinese"

!macro AcquireSetupMutex
  System::Call 'kernel32::CreateMutexW(p 0, i 0, w "Global\QLink.Windows.Setup") p .r0 ?e'
  Pop $1
  ${If} $0 == 0
  ${OrIf} $1 == 183
    MessageBox MB_OK|MB_ICONSTOP "另一个 QLink 安装或卸载程序正在运行，请等待其完成后重试。" /SD IDOK
    Abort
  ${EndIf}
  StrCpy $InstallMutex $0
!macroend

!macro RegisterUninstaller
  WriteRegStr HKLM "${UNINSTALL_KEY}" "DisplayName" "QLink"
  WriteRegStr HKLM "${UNINSTALL_KEY}" "Publisher" "QLink"
  WriteRegStr HKLM "${UNINSTALL_KEY}" "DisplayVersion" "${PRODUCT_VERSION}"
  WriteRegStr HKLM "${UNINSTALL_KEY}" "InstallLocation" "$INSTDIR"
  WriteRegStr HKLM "${UNINSTALL_KEY}" "DisplayIcon" "$INSTDIR\QLink.exe"
  WriteRegStr HKLM "${UNINSTALL_KEY}" "UninstallString" '"$INSTDIR\Uninstall.exe"'
  WriteRegDWORD HKLM "${UNINSTALL_KEY}" "NoModify" 1
  WriteRegDWORD HKLM "${UNINSTALL_KEY}" "NoRepair" 1
  DeleteRegKey HKLM "${LEGACY_UNINSTALL_KEY}"
!macroend

Function DirectoryPageShow
  ${If} $IsUpgrade == "1"
    EnableWindow $mui.DirectoryPage.Directory 0
    EnableWindow $mui.DirectoryPage.BrowseButton 0
  ${EndIf}
FunctionEnd

Function VerifyDirectory
  ${If} $IsUpgrade == "1"
    nsExec::ExecToStack '"$SetupHelper" validate-upgrade-dir "$INSTDIR"'
  ${Else}
    nsExec::ExecToStack '"$SetupHelper" validate-dir "$INSTDIR"'
  ${EndIf}
  Pop $0
  Pop $1
  ${If} $0 != 0
    MessageBox MB_OK|MB_ICONEXCLAMATION "$1"
    Abort
  ${EndIf}
FunctionEnd

Function LaunchQLink
  ${IfNot} ${Silent}
    nsExec::Exec '"$INSTDIR\resources\SetupSupport.exe" launch-app'
    Pop $0
    ${If} $0 != 0
      MessageBox MB_OK|MB_ICONEXCLAMATION "QLink 已安装完成，但未能自动启动。请从开始菜单或桌面快捷方式手动启动。" /SD IDOK
    ${EndIf}
  ${EndIf}
FunctionEnd

Function un.onInit
  SetRegView 64
  SetShellVarContext all
  ReadRegStr $0 HKLM "${SETUP_KEY}" "InstallLocation"
  ${If} $0 == ""
  ${OrIf} $INSTDIR != $0
    MessageBox MB_OK|MB_ICONSTOP "请从已注册的 QLink 安装目录运行卸载程序。" /SD IDOK
    Abort
  ${EndIf}
  !insertmacro AcquireSetupMutex
  StrCpy $2 $INSTDIR
  System::Call 'kernel32::GetFileAttributesW(w r2) i .r0'
  IntOp $1 $0 & 0x400
  ${If} $0 == -1
  ${OrIf} $1 != 0
    MessageBox MB_OK|MB_ICONSTOP "无法验证 QLink 安装目录。" /SD IDOK
    Abort
  ${EndIf}
  StrCpy $0 "$INSTDIR\resources"
  System::Call 'kernel32::GetFileAttributesW(w r0) i .r1'
  IntOp $2 $1 & 0x400
  ${If} $1 == -1
  ${OrIf} $2 != 0
    MessageBox MB_OK|MB_ICONSTOP "无法验证 QLink 资源目录。" /SD IDOK
    Abort
  ${EndIf}
  StrCpy $0 "$INSTDIR\resources\SetupSupport.exe"
  System::Call 'kernel32::GetFileAttributesW(w r0) i .r1'
  IntOp $2 $1 & 0x400
  ${If} $1 == -1
  ${OrIf} $2 != 0
    MessageBox MB_OK|MB_ICONSTOP "无法验证 QLink 安装辅助程序。" /SD IDOK
    Abort
  ${EndIf}
FunctionEnd

Section "QLink 主程序" HostComponent
  SectionIn RO
  ${If} $IsUpgrade == "1"
    nsExec::ExecToLog '"$SetupHelper" prepare-upgrade "$INSTDIR"'
    Pop $0
    ${If} $0 != 0
      SetErrorLevel 1
      Abort "无法为现有 QLink 安装准备更新，请查看安装详情日志。"
    ${EndIf}
  ${Else}
    ${If} $IsLegacyMigration == "1"
      nsExec::ExecToLog '"$SetupHelper" prepare-legacy-migration "$LegacyInstallDir"'
      Pop $0
      ${If} $0 != 0
        SetErrorLevel 1
        Abort "无法停止旧版安装，请先从系统托盘完全退出应用后重试。"
      ${EndIf}
    ${EndIf}
    nsExec::ExecToLog '"$SetupHelper" create-dir "$INSTDIR"'
    Pop $0
    ${If} $0 != 0
      SetErrorLevel 1
      Abort "无法创建受保护的安装文件夹，请查看安装详情日志。"
    ${EndIf}
  ${EndIf}
  SetOutPath "$INSTDIR"
  ClearErrors
  File /r "${PAYLOAD}\*"
  ${If} ${Errors}
    Goto installFailed
  ${EndIf}
  WriteUninstaller "$INSTDIR\Uninstall.exe"
  ${If} ${Errors}
    Goto installFailed
  ${EndIf}
  nsExec::ExecToLog '"$INSTDIR\resources\SetupSupport.exe" install'
  Pop $0
  ${If} $0 == 3
    !insertmacro RegisterUninstaller
    SetErrorLevel 1
    Abort "安装程序未能回滚全部组件，请先运行 QLink 卸载程序后再重试。"
  ${ElseIf} $0 != 0
    Goto installFailed
  ${EndIf}

  ; Best-effort clean migration: preserve legacy v4 config.json & silently remove old installs.
  nsExec::ExecToLog '"$INSTDIR\resources\SetupSupport.exe" cleanup-legacy'
  Pop $0

  CreateDirectory "$SMPROGRAMS\QLink"
  CreateShortCut "$SMPROGRAMS\QLink\QLink.lnk" "$INSTDIR\QLink.exe"
  CreateShortCut "$DESKTOP\QLink.lnk" "$INSTDIR\QLink.exe"
  !insertmacro RegisterUninstaller
  Goto installDone

installFailed:
  ${If} $IsUpgrade != "1"
    Delete "$INSTDIR\Uninstall.exe"
    !insertmacro DeletePayload
    RMDir "$INSTDIR"
  ${EndIf}
  SetErrorLevel 1
  Abort "QLink 安装失败，请查看安装详情日志。"
installDone:
SectionEnd

!ifdef VIGEM_SETUP
Section "ViGEmBus 虚拟手柄驱动" ViGemComponent
  SetOutPath "$INSTDIR\resources"
  File /oname=ViGEmBusSetup.exe "${VIGEM_SETUP}"
  nsExec::ExecToLog '"$INSTDIR\resources\SetupSupport.exe" vigem'
  Pop $0
  Delete "$INSTDIR\resources\ViGEmBusSetup.exe"
  ${If} $0 == 3010
    SetRebootFlag true
  ${ElseIf} $0 == 21
    DetailPrint "检测到已安装 ViGEmBus 驱动，安装程序已保留现有驱动。"
    MessageBox MB_OK|MB_ICONINFORMATION "检测到系统中已存在 ViGEmBus 驱动，已为您保留。如手柄不可用，请手动检查该驱动。" /SD IDOK
  ${ElseIf} $0 != 0
    DetailPrint "ViGEmBus 安装程序返回代码 $0。"
    MessageBox MB_OK|MB_ICONEXCLAMATION "ViGEmBus 驱动安装未完成，QLink 主程序已正常安装。" /SD IDOK
  ${EndIf}
SectionEnd
!endif

!ifdef VDD_PACKAGE
Section "虚拟显示器驱动（扩展副屏）" VddComponent
  SetOutPath "$INSTDIR\resources\vdd-driver"
  File "${VDD_PACKAGE}\MttVDD.inf"
  File "${VDD_PACKAGE}\MttVDD.dll"
  File /oname=MttVDD.cat "${VDD_PACKAGE}\mttvdd.cat"
  File "${VDD_PACKAGE}\vdd_settings.xml"
  File "${VDD_PACKAGE}\LICENSE.txt"
  nsExec::ExecToLog '"$INSTDIR\resources\SetupSupport.exe" vdd'
  Pop $0
  ${If} $0 == 3010
    SetRebootFlag true
  ${ElseIf} $0 != 0
    DetailPrint "虚拟显示器驱动安装返回代码 $0，可能是系统拦截或已存在驱动。"
    MessageBox MB_OK|MB_ICONEXCLAMATION "虚拟显示器驱动未能完成安装，QLink 主程序已正常安装。详情请查看安装日志。" /SD IDOK
  ${EndIf}
  SetOutPath "$INSTDIR"
SectionEnd
!endif

Function .onInit
  ${IfNot} ${IsNativeAMD64}
    MessageBox MB_OK|MB_ICONSTOP "此 QLink 安装包仅支持 64 位（x64）Windows 系统。" /SD IDOK
    Abort
  ${EndIf}
  SetRegView 64
  SetShellVarContext all
  !insertmacro AcquireSetupMutex
  StrCpy $IsUpgrade "0"
  StrCpy $ExistingInstallDir ""
  StrCpy $IsLegacyMigration "0"
  StrCpy $LegacyInstallDir ""
  ReadRegStr $0 HKLM "${SETUP_KEY}" "SetupIdentifier"
  ReadRegStr $1 HKLM "${SETUP_KEY}" "InstallLocation"
  ${If} $0 == "QLink.Windows.x64"
  ${AndIf} $1 != ""
  ${AndIf} ${FileExists} "$1"
    StrCpy $IsUpgrade "1"
    StrCpy $ExistingInstallDir $1
    StrCpy $INSTDIR $1
    StrCpy $DirectoryPageText "检测到已安装的 QLink，将在原目录进行原地升级。如需更改安装路径，请先卸载现有版本（用户配置会自动保留）。"
  ${ElseIf} $0 != ""
    MessageBox MB_OK|MB_ICONSTOP "检测到异常的 QLink 安装记录，请先退出并卸载现有版本后再继续安装（用户配置会自动保留）。" /SD IDOK
    Abort
  ${Else}
    ReadRegStr $2 HKLM "${LEGACY_SETUP_KEY}" "SetupIdentifier"
    ReadRegStr $3 HKLM "${LEGACY_SETUP_KEY}" "InstallLocation"
    ${If} $2 == "SideLantern.Windows.x64"
    ${AndIf} $3 != ""
    ${AndIf} ${FileExists} "$3"
      StrCpy $IsLegacyMigration "1"
      StrCpy $LegacyInstallDir $3
      StrCpy $DirectoryPageText "检测到旧版安装，本次安装将自动迁移至新的 QLink 目录并清理旧目录（您的配对与配置会完整保留）。"
    ${Else}
      StrCpy $DirectoryPageText "请选择一个位于本地 NTFS 磁盘的新建或空文件夹，用于安装 QLink。"
    ${EndIf}
  ${EndIf}
  ; Keep elevated preflight code under the system-protected directory.
  System::Call 'kernel32::GetTempFileNameW(w "$PROGRAMFILES64", w "QLK", i 0, w .r0) i .r1'
  ${If} $1 == 0
    MessageBox MB_OK|MB_ICONSTOP "安装程序无法创建受保护的预检辅助文件。" /SD IDOK
    Abort
  ${EndIf}
  StrCpy $SetupHelper $0
  ClearErrors
  File "/oname=$SetupHelper" "${PAYLOAD}\resources\SetupSupport.exe"
  ${If} ${Errors}
    Delete "$SetupHelper"
    Abort "安装程序无法释放受保护的预检辅助文件。"
  ${EndIf}
  !ifdef VIGEM_SETUP
    nsExec::ExecToLog '"$SetupHelper" vigem-status'
    Pop $0
    ${If} $0 == 0
      SectionSetText ${ViGemComponent} "ViGEmBus 虚拟手柄驱动（已安装，将直接复用）"
      SectionSetFlags ${ViGemComponent} ${SF_RO}
    ${ElseIf} $0 != 10
      SectionSetText ${ViGemComponent} "ViGEmBus 虚拟手柄驱动（已存在，保持不变）"
      SectionSetFlags ${ViGemComponent} ${SF_RO}
    ${EndIf}
  !endif
  !ifdef VDD_PACKAGE
    nsExec::ExecToLog '"$SetupHelper" vdd-status'
    Pop $0
    ${If} $0 == 0
      SectionSetText ${VddComponent} "虚拟显示器驱动（已安装，将直接复用）"
      SectionSetFlags ${VddComponent} ${SF_RO}
    ${ElseIf} $0 != 10
      SectionSetText ${VddComponent} "虚拟显示器驱动（已存在，保持不变）"
      SectionSetFlags ${VddComponent} ${SF_RO}
    ${EndIf}
  !endif
FunctionEnd

Function .onInstSuccess
  Delete "$SetupHelper"
FunctionEnd

Function .onInstFailed
  Delete "$SetupHelper"
FunctionEnd

Function CleanSetupHelper
  Delete "$SetupHelper"
FunctionEnd

!insertmacro MUI_FUNCTION_DESCRIPTION_BEGIN
  !insertmacro MUI_DESCRIPTION_TEXT ${HostComponent} "安装 QLink 桌面客户端、被控主机引擎与 Windows 后台串流服务。"
  !ifdef VIGEM_SETUP
    !insertmacro MUI_DESCRIPTION_TEXT ${ViGemComponent} "启用远程虚拟手柄输入支持；若系统已安装兼容版本将自动复用。"
  !endif
  !ifdef VDD_PACKAGE
    !insertmacro MUI_DESCRIPTION_TEXT ${VddComponent} "添加 Windows 虚拟显示器，支持无头模式串流及手机/平板无线扩展副屏。"
  !endif
!insertmacro MUI_FUNCTION_DESCRIPTION_END

Section "Uninstall"
  nsExec::ExecToLog '"$INSTDIR\resources\SetupSupport.exe" uninstall'
  Pop $0
  ${If} $0 != 0
    SetErrorLevel 1
    Abort "无法卸载 QLink。请先从系统托盘完全退出 QLink 后重试，并查看卸载详情日志。"
  ${EndIf}
  DeleteRegKey HKLM "${UNINSTALL_KEY}"
  DeleteRegKey HKLM "${LEGACY_UNINSTALL_KEY}"
  Delete "$SMPROGRAMS\QLink\QLink.lnk"
  RMDir "$SMPROGRAMS\QLink"
  Delete "$DESKTOP\QLink.lnk"
  Delete "$SMPROGRAMS\SideLantern\SideLantern.lnk"
  RMDir "$SMPROGRAMS\SideLantern"
  Delete "$INSTDIR\resources\ViGEmBusSetup.exe"
  Delete "$INSTDIR\resources\vdd-driver\MttVDD.inf"
  Delete "$INSTDIR\resources\vdd-driver\MttVDD.dll"
  Delete "$INSTDIR\resources\vdd-driver\MttVDD.cat"
  Delete "$INSTDIR\resources\vdd-driver\vdd_settings.xml"
  Delete "$INSTDIR\resources\vdd-driver\LICENSE.txt"
  RMDir "$INSTDIR\resources\vdd-driver"
  Delete "$INSTDIR\Uninstall.exe"
  !insertmacro DeletePayload
  ; Remove files the payload list cannot know about, because Setup refuses to
  ; install into a folder that still exists after a previous uninstall.
  RMDir /r "$INSTDIR"
SectionEnd
