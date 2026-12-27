// Unpacks every sample and compares the result (run.sh)
import Foundation
let d=URL(fileURLWithPath:CommandLine.arguments[1]); let fm=FileManager.default; var bad=0
let expected=try! JSONSerialization.jsonObject(with:Data(contentsOf:d.appendingPathComponent("expect.json"))) as! [String:String]
func h(_ u:URL)->String{var s=SHA256x();s.update(try! Data(contentsOf:u));return s.hex()}
struct SHA256x{var c=CRC32();mutating func update(_ x:Data){x.withUnsafeBytes{c.update($0)}};func hex()->String{String(format:"%08x",c.value)}}
func run(_ name:String,_ want:String,free:Int64=1<<40,cancelAfter:Int=Int.max){
  let t=d.appendingPathComponent("out/target"),w=d.appendingPathComponent("out/work"); try? fm.removeItem(at:d.appendingPathComponent("out"))
  try! fm.createDirectory(at:t,withIntermediateDirectories:true); try! Data("old".utf8).write(to:t.appendingPathComponent("marker"))
  var got="", calls=0, last:(UInt64,UInt64)=(0,0), mono=true
  do { switch try MCLA.unpack(d.appendingPathComponent(name),to:t,work:w,free:free,cancelled:{calls>cancelAfter},progress:{a,b,_ in calls+=1; if a<last.0 {mono=false}; last=(a,b)}) {
    case .game: got="game"
      var files=[String:String](); for case let u as URL in fm.enumerator(at:t,includingPropertiesForKeys:nil)! { var dir:ObjCBool=false; fm.fileExists(atPath:u.path,isDirectory:&dir); if !dir.boolValue { files[String(u.path.dropFirst(t.path.count+1))]=h(u) } }
      if files != expected { got="game but files differ: \(files.keys.sorted())" }
      if last.0 != last.1 || !mono { got+=" progress \(last) \(mono)" }
    case .engine(let a): got="engine "+a.lastPathComponent }
  } catch { got="\(error)"; if !fm.fileExists(atPath:t.appendingPathComponent("marker").path) { got+=" OLD LOST" } }
  let ok = got==want; if !ok {bad+=1}; print(ok ? "ok  ":"BAD ",name,"→",got, ok ? "":"wanted \(want)")
}
for l in try! String(contentsOf:d.appendingPathComponent("cases.txt"),encoding:.utf8).split(separator:"\n") { let p=l.split(separator:"\t").map(String.init); run(p[0],p[1],free:p.count>2 ? Int64(p[2])! : 1<<40,cancelAfter:p.count>3 ? Int(p[3])! : Int.max) }
print(bad==0 ? "ALL OK":"\(bad) BAD"); exit(bad==0 ? 0:1)
