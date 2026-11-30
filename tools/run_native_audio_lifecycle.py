"""Production audio lifecycle with blocked synthetic drivers; no microphone/network."""
from datetime import datetime, timezone
import argparse,hashlib,json,subprocess,tempfile,wave
from pathlib import Path
from macos_sdk import select_sdk
ROOT=Path(__file__).resolve().parents[1]

def main():
    parser=argparse.ArgumentParser()
    parser.add_argument('--apple-local',action='store_true',help='Also replay synthetic Mandarin through the installed Apple speech model')
    args=parser.parse_args()
    project=ROOT/'enhanced-squirrel'; build=project/'build'
    bins=build/'swift-clt/arm64-apple-macosx/debug'
    names=['VoiceSession.swift','AudioOperationDeadline.swift','AudioCapture.swift','PCMBufferConverter.swift','StreamingSession.swift','AppleVoiceSession.swift','AppleSpeechRecognizer.swift']
    sources=[project/'Enhancements/Sources/VoiceHelper'/name for name in names]+[ROOT/'tools/NativeAudioLifecycleProbe.swift']
    objects=[p for module in ['EnhancementCore','EnhancementIPC'] for p in sorted((bins/(module+'.build')).glob('*.swift.o'))]
    binary=build/'NativeAudioLifecycleProbe'
    command=['xcrun','swiftc','-O','-swift-version','5','-sdk',select_sdk(),'-I',str(bins/'Modules'),*map(str,sources),*map(str,objects),'-o',str(binary)]
    subprocess.run(command,check=True)
    run=subprocess.run([str(binary)],capture_output=True,text=True,timeout=15)
    report=json.loads(run.stdout)
    for flag in ['--fatal-start','--fatal-stop']:
        fatal=subprocess.run([str(binary),flag],capture_output=True,text=True,timeout=5)
        report['checks'].append({'name':'real_helper_exit_'+flag[2:],'passed':fatal.returncode==74,'exit_code':fatal.returncode})
    if args.apple_local:
        with tempfile.TemporaryDirectory(prefix='squirrel-apple-voice-') as work:
            audio=Path(work)/'mandarin.aiff'
            wav=Path(work)/'mandarin.wav'
            pcm=Path(work)/'mandarin.pcm'
            subprocess.run(['/usr/bin/say','-v','Tingting','-o',audio,'今天的天气很好。明天我们一起去公园散步。'],check=True)
            subprocess.run(['/usr/bin/afconvert','-f','WAVE','-d','LEI16@16000','-c','1',audio,wav],check=True)
            with wave.open(str(wav),'rb') as track:
                pcm.write_bytes(track.readframes(track.getnframes()))
            result=subprocess.run([str(binary),'--apple-pcm',str(pcm)],capture_output=True,text=True,timeout=45)
            if result.stderr: print(result.stderr[-1200:])
            case=json.loads(result.stdout)
            report['apple_local']=case
            report['checks'].append({'name':'real_apple_mandarin_from_pcm','passed':result.returncode==0 and case['status']=='PASS'})
    report.update(utc=datetime.now(timezone.utc).isoformat(),compile_argv=command,exit_code=run.returncode,
        source_sha256={str(p.relative_to(ROOT)):hashlib.sha256(p.read_bytes()).hexdigest() for p in sources+[project/'Enhancements/Sources/EnhancementCore/VoiceOwnerDeadline.swift',Path(__file__)]})
    report['status']='PASS' if run.returncode==0 and all(c['passed'] for c in report['checks']) else 'FAIL'
    (ROOT/'evidence/macos-audio-lifecycle.json').write_text(json.dumps(report,ensure_ascii=False,indent=2)+'\n')
    print(json.dumps({'status':report['status'],'checks':len(report['checks']),'failures':[c for c in report['checks'] if not c['passed']]},ensure_ascii=False))
    return int(report['status']!='PASS')

if __name__=='__main__':raise SystemExit(main())
