# Reproducible terminal demo of a real runaway-logger session.
# Run via `make demo` (requires Docker and VHS).

Output docs/assets/demo.gif

Set Shell "bash"
Set FontSize 15
Set Width 1000
Set Height 560
Set Padding 18
Set Framerate 15
Set TypingSpeed 45ms
Set Theme "TokyoNight"

Hide
Type `export PATH="$PWD/bin:$PATH" SEV_HOME=/tmp/sev-demo-home PS1="$ "`
Enter
Type `rm -rf /tmp/sev-demo-home && clear`
Enter
Sleep 500ms
Show

Sleep 500ms
Type "sev start runaway-logger"
Enter
Wait+Screen@60s /sev@runaway-logger/
Sleep 1500ms

Type "ls -lh /var/log/wren/agent.log"
Enter
Sleep 1200ms

Type "ps -ef --forest"
Enter
Sleep 2200ms

Type "pkill -TERM -f wren-supervise; pkill -TERM -f wren-agent"
Enter
Sleep 1500ms

Type "ls -lh /var/log/wren/agent.log"
Enter
Sleep 1200ms

Type "exit"
Enter
Wait+Screen@15s /Detached from/
Sleep 800ms

Type "sev check"
Enter
Wait+Screen@30s /PASSED/
Sleep 2500ms

Type "sev stop"
Enter
Wait+Screen@30s /Stopped/
Sleep 1500ms
