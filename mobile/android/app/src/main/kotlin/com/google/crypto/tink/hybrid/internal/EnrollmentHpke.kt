package com.google.crypto.tink.hybrid.internal

import build.agora.astation_mobile.MobileManagerHandoff

/** Tink 1.24 exposes base sender setup with package visibility. HybridEncrypt has no AAD parameter. */
internal fun sealEnrollment(publicKey: ByteArray, plaintext: ByteArray, info: ByteArray, aad: ByteArray): Pair<ByteArray, ByteArray> {
    require(publicKey.size == 32 && plaintext.size in 1..8984 && info.size in 1..65536 && aad.size in 1..16384)
    val sender = HpkeContext.createSenderContext(publicKey, HpkePrimitiveFactory.createKem(byteArrayOf(0, 0x20)),
        HpkePrimitiveFactory.createKdf(byteArrayOf(0, 1)), HpkePrimitiveFactory.createAead(byteArrayOf(0, 3)), info)
    return sender.encapsulatedKey to sender.seal(plaintext, aad)
}

/** A manager handoff's sealed part, with its JCS context as AAD. */
internal fun sealManagerHandoff(publicKey: ByteArray, plaintext: ByteArray, info: ByteArray, aad: ByteArray): Pair<ByteArray, ByteArray> {
    require(publicKey.size == 32 && plaintext.size in 1..MobileManagerHandoff.MAXIMUM_PAYLOAD_BYTES && info.size in 1..65536 &&
        aad.size in 1..16384)
    val sender = HpkeContext.createSenderContext(publicKey, HpkePrimitiveFactory.createKem(byteArrayOf(0, 0x20)),
        HpkePrimitiveFactory.createKdf(byteArrayOf(0, 1)), HpkePrimitiveFactory.createAead(byteArrayOf(0, 3)), info)
    return sender.encapsulatedKey to sender.seal(plaintext, aad)
}
