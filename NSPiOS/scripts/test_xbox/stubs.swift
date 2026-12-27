import Foundation
func L(_ en: String, _ de: String) -> String { en }
enum PackageError: Error { case cancelled }
enum Archive { static func canOpen(_ u: URL)->Bool{["rar","7z"].contains(u.pathExtension)}
 static func extract(_ s: URL,to d: URL,cancelled:()->Bool={false}) throws { let p=Process(); p.executableURL=URL(fileURLWithPath:"/usr/bin/python3"); p.arguments=["-I","-c","import tarfile,sys;tarfile.open(sys.argv[1]).extractall(sys.argv[2])",s.path,d.path]; try p.run(); p.waitUntilExit() } }
