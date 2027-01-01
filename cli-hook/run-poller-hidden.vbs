' Hidden-window launcher for the scheduled heartbeat poller's Task Scheduler
' action - see install-heartbeat-poller.ps1. wscript.exe (unlike cscript.exe,
' or running node.exe directly) never allocates a console window for
' anything it runs, so invoking THIS script via wscript.exe is what actually
' suppresses the flash Task Scheduler would otherwise show every time the
' trigger fires.
'
' Safe to do this way, unlike the Claude Code hook itself: the hook needs
' Claude Code's JSON payload piped to it over stdin, and wscript.exe cannot
' relay piped stdin to a child process (WScript.StdIn only works under
' cscript.exe). scheduled-heartbeat-poller.js has no such requirement - it
' reads ~/.claude.json directly and takes no input - so there is nothing to
' relay here, just launch node and wait for it to finish.
'
' Argument 0: full path to scheduled-heartbeat-poller.js.
Set objShell = CreateObject("WScript.Shell")
objShell.Run "node.exe " & Chr(34) & WScript.Arguments(0) & Chr(34), 0, True
