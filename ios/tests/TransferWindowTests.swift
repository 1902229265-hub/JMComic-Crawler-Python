import Foundation

@main
struct WindowTests {
    static func main() {
        for mode in [0,2,4,8,12,16] {
            var window = TransferWindow()
            window.configure(mode:mode,background:false)
            let all = Set(0..<1964)
            for i in all { window.submit(i); window.submit(i) }
            var seen = Set<Int>(), completed = Set<Int>()
            var counter = 0, systemID = 0, localID = 0
            func pump() {
                let lane = window.lane
                let batch = Array(window.pending.prefix(window.capacity))
                for i in batch {
                    if lane == .foreground { localID += 1 } else { systemID += 1 }
                    let id = lane == .foreground ? localID : systemID
                    precondition(seen.insert(i).inserted)
                    precondition(window.claim(i,id,lane,now:Double(counter)))
                    precondition(!window.claim(i,id,lane == .foreground ? .system : .foreground,now:0))
                    window.submit(i)
                    precondition(!window.pending.contains(i))
                }
                precondition(window.count + window.pending.count + completed.count == 1964)
            }
            func drain() {
                counter += 1
                for (i,id) in window.foreground {
                    precondition(!window.accepts(i,id,.system,reconciling:true))
                    window.finish(i,id,.foreground,success:true,now:Double(counter))
                    precondition(!window.accepts(i,id,.foreground) && completed.insert(i).inserted)
                }
                for (i,id) in window.system {
                    precondition(!window.accepts(i,id,.foreground))
                    window.finish(i,id,.system,success:true,now:Double(counter))
                    precondition(!window.accepts(i,id,.system) && completed.insert(i).inserted)
                }
            }
            for round in 0..<10 {
                pump()
                window.setBackground(true)
                if round%2 == 0 { pump() }
                precondition(!window.pending.isEmpty)
                window.setBackground(false)
                precondition(window.lane == .foreground)
                drain(); pump()
                precondition(!window.foreground.isEmpty)
            }
            while window.count > 0 || !window.pending.isEmpty {
                precondition(counter < 2100)
                drain(); pump()
            }
            precondition(seen == all && completed == all)
            print("scheduler only: mode=\(mode), 10 incomplete handoffs, unique receipts=\(completed.count)")
        }
        var old = TransferWindow()
        old.configure(mode:nil,background:false)
        precondition(old.lane == .system)
        precondition(old.claim(1,8,.system,now:0))
        old.clearSystem()
        precondition(old.claim(1,9,.system,now:1))
        old.finish(1,8,.system,success:true,now:2)
        precondition(old.accepts(1,9,.system))
        var ranking = ImageHostRanking()
        let first = URL(string:"https://origin.invalid/media/photos/1/0.png?v=1")!
        let candidates = ["a.invalid","b.invalid","bad/name"]
        let a = ranking.requestURL(first,candidates:candidates,index:0,now:0)
        let b = ranking.requestURL(first,candidates:candidates,index:1,now:0)
        precondition(a.host == "a.invalid" && b.host == "b.invalid" && a.query == "v=1")
        ranking.finished(0,size:3000,now:0.8)
        ranking.finished(1,size:3000,now:0.2)
        precondition(ranking.requestURL(first,candidates:candidates,index:2,now:1).host == "b.invalid")
        let signed = URL(string:"https://origin.invalid/media/photos/1/0.png?signature=test")!
        precondition(ranking.requestURL(signed,candidates:candidates,index:3,now:1) == signed)
        var rate = ReceiptRate()
        rate.reset(0,0,0)
        precondition(rate.sample(2,4_000_000,10).contains("5.00"))
    }
}
