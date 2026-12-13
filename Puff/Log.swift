import os

/// `just log` で見られるログ。原因を追えるよう、エラー内容は伏せずに出す。
let log = Logger(subsystem: "com.khirayama.puff", category: "sync")
