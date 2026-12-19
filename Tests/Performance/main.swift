import Foundation

typealias Grid = ProbeLogic.Grid
var random: UInt64 = 47
func rng(_ n: Int) -> Int {
  random = random &* 6_364_136_223_846_793_005 &+ 1
  return Int(random >> 32) % n
}
let a = Grid(width: 96, height: 208, gray: Array(repeating: 0, count: 96 * 208))
let r = CGSize(width: 0.14, height: 0.08)
let start = CGPoint(x: 0.25, y: 0.25)
let end = CGPoint(x: 0.75, y: 0.75)
var inputs = [Grid]()
for i in 0..<1000 {
  var buf = a.gray
  for _ in 0..<rng(900) { buf[rng(buf.count)] = UInt8(rng(256)) }
  for j in [24 + 52 * 96, 72 + 156 * 96] {
    for y in 0..<5 { for x in 0..<5 { buf[j + y * 96 + x] = 255 } }
  }
  let b = Grid(width: 96, height: 208, gray: buf)
  if i < 64 { inputs.append(b) }
  let p = i % 3 == 0 ? start : CGPoint(x: Double(rng(110)) / 100, y: Double(rng(110)) / 100)
  let q = i % 3 == 0 ? end : CGPoint(x: Double(rng(110)) / 100, y: Double(rng(110)) / 100)
  let s = i % 2 == 0 ? r : CGSize(width: Double(rng(60)) / 100, height: Double(rng(40)) / 100)
  let old = BaselineMath.pointerShift(
    before: a, after: b, expectedStart: p, expectedEnd: q, radius: s)
  let new = PointerMath.pointerShift(
    before: a, after: b, expectedStart: p, expectedEnd: q, radius: s)
  precondition(old?.start == new?.start && old?.end == new?.end)
  precondition(
    BaselineMath.largestChange(around: p, before: a, after: b, radius: s)
      == PointerMath.largestChange(around: p, before: a, after: b, radius: s))
}
print("1000 differential checks passed")
func run(_ f: (Grid, Grid, CGPoint, CGPoint, CGSize) -> (start: CGPoint, end: CGPoint)?) {
  var count = 0
  var samples = [Double]()
  for _ in 0..<25 {
    let t = DispatchTime.now().uptimeNanoseconds
    for b in inputs { if f(a, b, start, end, r) != nil { count += 1 } }
    samples.append(Double(DispatchTime.now().uptimeNanoseconds - t) / 64000)
  }
  print(count, samples.sorted()[12], samples.sorted()[23])
}
print(
  "Pointer detection, matches / median / p95 in us per pair (64-pair batches), baseline then candidate"
)
run(BaselineMath.pointerShift)
run(PointerMath.pointerShift)

let node = "sample-\"\\/\nテスト"
func note(_ pcm: [Int16], _ encode: (String, [Int16]) -> Data) -> NSDictionary {
  try! JSONSerialization.jsonObject(with: encode(node, pcm)) as! NSDictionary
}
for n in [0, 1, 2, 127, 48_000, 320_000] {
  let pcm = (0..<n).map { _ in Int16(truncatingIfNeeded: rng(65536)) }
  precondition(note(pcm, BaselineVoice.body) == note(pcm, MuseVoiceNote.body))
}
print("6 decoded voice bodies match (empty to 20 s)")
let pcm = (0..<48_000).map { _ in Int16(truncatingIfNeeded: rng(65536)) }
func measureVoice(_ encode: (String, [Int16]) -> Data) {
  var samples = [Double]()
  for _ in 0..<51 {
    let start = DispatchTime.now().uptimeNanoseconds
    let data = encode(node, pcm)
    samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1000)
    precondition(data.count > 128_000)
  }
  print(samples.sorted()[25], samples.sorted()[48])
}
print("3 s voice body, median / p95 in us, baseline then candidate")
measureVoice(BaselineVoice.body)
measureVoice(MuseVoiceNote.body)
