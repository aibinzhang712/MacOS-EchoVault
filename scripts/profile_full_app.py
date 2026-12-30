#!/usr/bin/env python3
"""Build an isolated, release-optimized EchoVault with controlled audio sources.
Never edits the input tree. Only start the instrumented copy via the run subcommand.
"""
import argparse, os, pathlib, plistlib, shutil, subprocess
P=pathlib.Path
HERE=P(__file__).resolve().parent
LAB=HERE.parent/'build'/'qa293'
def replace(file,old,new):
    data=file.read_text()
    if data.count(old)!=1: raise RuntimeError(f"Expected one match for {old!r} in {file}")
    file.write_text(data.replace(old,new))
def between(file,start,end,new):
    data=file.read_text()
    a=data.index(start)
    b=data.index(end,a)
    file.write_text(data[:a]+new+data[b:])
def build(src,lab):
    lab.mkdir(parents=True,exist_ok=False)
    shutil.copytree(src/'Sources',lab/'Sources')
    shutil.copytree(src/'CLI',lab/'CLI')
    shutil.copyfile(src/'project.yml',lab/'project.yml')
    s=lab/'Sources'
    app=s/'App/EchoVaultApp.swift'
    state=s/'App/AppState.swift'
    coord=s/'Recorder/RecordingCoordinator.swift'
    mic=s/'CoreAudio/MicCaptureEngine.swift'
    tap=s/'CoreAudio/SystemAudioTap.swift'
    replace(lab/'project.yml','    PRODUCT_NAME: EchoVault','    PRODUCT_NAME: EchoVaultProfile\n    SWIFT_ACTIVE_COMPILATION_CONDITIONS: OFFLINE_INPUT_FIXTURES')
    replace(lab/'project.yml','PRODUCT_BUNDLE_IDENTIFIER: com.aibinzhang.EchoVault\n','PRODUCT_BUNDLE_IDENTIFIER: com.aibinzhang.EchoVault.Profile\n')
    replace(lab/'project.yml','CFBundleDisplayName: EchoVault','CFBundleDisplayName: EchoVaultProfile')
    replace(lab/'project.yml','        CODE_SIGN_ENTITLEMENTS: Sources/App/EchoVault.entitlements\n','')
    # Do not ask the OS for capture permissions, input monitoring, or login items.
    replace(state,'        let ud: UserDefaults? = isDiagnosticSession ? nil : .standard','        let ud: UserDefaults? = nil')
    between(state,'        refreshLaunchAtLoginStatus()\n','    deinit {','''        micAuthStatus = .authorized
        systemAudioPermissionStatus = .authorized
    }

''')
    between(state,'    func requestPermissionsIfNeeded(', '    private func checkSystemAudioPermission(','''    func requestPermissionsIfNeeded(completion: @escaping @MainActor (Bool) -> Void) {
        completion(true)
    }

''')
    replace(app,'            isPreview: diagnostic,','            isPreview: true,')
    replace(app,'        let coord = RecordingCoordinator(appState: state)','''        let root = AppWorkload.root
        state.vaultRootPath = root.appendingPathComponent("Vault").path
        state.quickSaveRootPath = root.appendingPathComponent("Saved").path
        state.inboxRootPath = ""
        state.deliverToInbox = false
        state.playFeedbackSounds = false
        state.autoDetectCall = false
        let coord = RecordingCoordinator(appState: state, archiver: AudioFileArchiver(recoveryRoot: root.appendingPathComponent("Recovery")))''')
    between(app,'        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {','    func applicationShouldTerminate(','''        statusItem.button?.toolTip = "EchoVault · 合成信号测试"
        AppWorkload.run(state, coord)
    }

''')
    coord.write_text(coord.read_text().replace('FileManager.default.temporaryDirectory','AppWorkload.root'))
    replace(coord,'if stop.interruption == nil && !appState.privacyMode {','if stop.interruption == nil && !appState.privacyMode && !AppWorkload.isProfile {')
    # Replace device startup only. Exercise both normal callback consumers,
    # generation checks, the writer, the app delegate and the live UI.
    between(mic,'    func start(preferBuiltInOverBluetooth:', '    func stop() {','''    func start(preferBuiltInOverBluetooth: Bool = true) throws {
        AppWorkload.source.activate(self)
    }

''')
    between(tap,'    func start() throws {','    func stop() {','''    func start() throws {
        try AppWorkload.source.activate(self)
    }

''')
    replace(s/'CoreAudio/AudioDeviceMonitor.swift','        let candidates = active ? Self.activeCandidateInputProcesses() : []','        let candidates: [(pid: pid_t, bundleID: String, displayName: String?)] = []')
    between(s/'CoreAudio/AudioDeviceMonitor.swift','    private static func otherPlaybackActive() -> Bool? {','    /// Inspects ','''    private static func otherPlaybackActive() -> Bool? { true }

''')
    shutil.copyfile(HERE/'AppWorkload.swift',s/'App/AppWorkload.swift')
    subprocess.run(['xcodegen','generate'],cwd=lab,check=True)
    subprocess.run(['xcodebuild','-quiet','-jobs','1','-configuration','Release','-scheme','EchoVault',
                    '-derivedDataPath',str(lab/'DD'),'build'],cwd=lab,check=True)
    built=lab/'DD/Build/Products/Release/EchoVaultProfile.app'
    info=plistlib.loads((built/'Contents/Info.plist').read_bytes())
    assert info['CFBundleIdentifier']=='com.aibinzhang.EchoVault.Profile'
    assert info['CFBundleExecutable']=='EchoVaultProfile'
    shutil.copytree(built,lab/built.name)
    shutil.rmtree(lab/'DD')
    print('Built instrumented app', info['CFBundleShortVersionString'])
def run(lab,idle,duration,cool,tag):
    observer=LAB/'ev-observe'
    source=HERE/'observe_app_resources.swift'
    if not observer.is_file() or source.stat().st_mtime>observer.stat().st_mtime:
        subprocess.run(['xcrun','swiftc','-parse-as-library','-O',source,'-o',observer],check=True)
    exe=lab/'EchoVaultProfile.app/Contents/MacOS/EchoVaultProfile'
    if not exe.is_file() or not all(2<=x<=7200 and x%2==0 for x in (idle,duration,cool)):
        raise ValueError("Build the profile first and specify even lengths from 2 to 7200 seconds")
    work=lab/('run-'+tag)
    work.mkdir(mode=0o700,exist_ok=False)
    appenv={**os.environ,'EV_LAB':str(work),'ECHOVAULT_APP_SUPPORT_DIR':str(work),'EV_IDLE':str(idle),'EV_ACTIVE':str(duration),'EV_COOL':str(cool)}
    with (work/'events.log').open('wb') as log, (work/'samples.jsonl').open('wb') as stats:
        proc=subprocess.Popen([exe],env=appenv,stdout=log,stderr=subprocess.STDOUT)
        print('Isolated profile PID',proc.pid,flush=True)
        monitor=None
        try:
            monitor=subprocess.Popen([observer,str(proc.pid),str(idle+duration+cool+60)],stdout=stats,stderr=log)
            status=proc.wait(timeout=idle+duration+cool+90)
        finally:
            if proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=20)
            if monitor is not None:
                if monitor.poll() is None: monitor.terminate()
                monitor.wait(timeout=10)
    if status or 'EV_EVENT passed' not in (work/'events.log').read_text() or (work/'samples.jsonl').stat().st_size<256:
        raise RuntimeError("Inspect isolated events.log and samples.jsonl")
    print('PASS',lab.name,tag)
if __name__=='__main__':
    p=argparse.ArgumentParser()
    p.add_argument('action',choices=('build','run'))
    p.add_argument('name')
    p.add_argument('--src',type=P,default=HERE.parent)
    p.add_argument('--idle',type=int,default=60)
    p.add_argument('--active',type=int,default=180)
    p.add_argument('--cool',type=int,default=30)
    p.add_argument('--tag',default='test')
    x=p.parse_args()
    if not x.name.isalnum() or not x.tag.isalnum(): p.error("Use alphanumeric labels")
    if x.action=='build': build(x.src.resolve(),LAB/x.name)
    else: run(LAB/x.name,x.idle,x.active,x.cool,x.tag)
