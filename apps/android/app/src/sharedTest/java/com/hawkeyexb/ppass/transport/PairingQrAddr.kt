// JVM 单测与 androidTest 共用的配对码连接地址解析辅助（配对码只带 node 与 relay URL，由此统一重建 PeerAddr）。
package com.hawkeyexb.ppass.transport

import com.hawkeyexb.ppass.ffi.parsePairLink

/** 与 `PairFlow.pairWithQr` 同源：配对串交给 Rust 核心的唯一解析器，再从 PeerAddr token 取可连接地址；畸形串直接抛出。 */
fun addrOf(qr: String): PeerAddrParts = parsePeerAddrToken(parsePairLink(qr.trim()).peerToken)
