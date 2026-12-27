// swift replace.swift NEW OLD: puts the app NEW where OLD is, in one step, so that at no moment there is no
// app or half of one. OLD ends up where NEW was. Both must be on the same disk.
import Darwin

let (new, old) = (CommandLine.arguments[1], CommandLine.arguments[2])
if renamex_np(new, old, UInt32(RENAME_SWAP)) == 0 { exit(0) }
if errno == ENOENT && renamex_np(new, old, UInt32(RENAME_EXCL)) == 0 { exit(0) }
perror("replacing \(old)")
exit(1)
