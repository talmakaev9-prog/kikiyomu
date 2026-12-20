; Run by the Windows installer after the files are copied (see tauri.windows.conf.json).
; The built-in voice needs the Visual C++ runtime; the installer carries Microsoft's own copy and runs it only when the runtime is missing.
!macro NSIS_HOOK_POSTINSTALL
  ReadRegDWORD $0 HKLM "SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64" "Installed"
  ${If} $0 != 1
    IfFileExists "$INSTDIR\vc_redist.x64.exe" 0 +2
      ExecWait '"$INSTDIR\vc_redist.x64.exe" /install /quiet /norestart'
  ${EndIf}
  Delete "$INSTDIR\vc_redist.x64.exe"
!macroend

; The graphics card pack replaces some of the program's own files, so an install over it puts the plain ones back.
; Forget the pack then (the app offers it again) instead of running graphics card libraries against the wrong engine.
!macro NSIS_HOOK_PREINSTALL
  Delete "$INSTDIR\onnxruntime_providers_cuda.dll"
!macroend

; Uninstalling removes the pack's libraries too (the library folder and your books are never touched).
!macro NSIS_HOOK_POSTUNINSTALL
  Delete "$INSTDIR\onnxruntime_providers_cuda.dll"
  Delete "$INSTDIR\cudart64_110.dll"
  Delete "$INSTDIR\cublas*64_11.dll"
  Delete "$INSTDIR\cufft64_10.dll"
  Delete "$INSTDIR\cudnn*64_8.dll"
  Delete "$INSTDIR\*.dll.old"
  RMDir /r "$INSTDIR\pack.tmp"
!macroend
