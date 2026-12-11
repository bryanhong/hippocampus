import Foundation
import llama

/// EmbeddingGemma on llama.cpp, on the GPU. Turns texts into the same
/// vectors Ollama makes from the same model build: tokenized with special
/// tokens added, mean-pooled through the model's projection layers, and
/// scaled to length 1. Not thread-safe; EmbedServer calls it from one queue.
final class Embedder {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// Longest input in tokens; longer ones are cut, as Ollama's
    /// "truncate": true does with the model's 2,048-token context.
    let maxTokens = 2048
    /// Sequences embedded together in one pass.
    let maxSeqs = 16

    private let model: OpaquePointer
    private let ctx: OpaquePointer
    private let vocab: OpaquePointer
    private let width: Int
    private let encodeOnly: Bool

    init(modelPath: String) throws {
        // llama.cpp logs every tensor it loads; keep only warnings and errors.
        llama_log_set({ level, text, _ in
            guard let text, level.rawValue >= GGML_LOG_LEVEL_WARN.rawValue else { return }
            fputs(text, stderr)
        }, nil)
        llama_backend_init()
        var mp = llama_model_default_params()
        #if arch(x86_64)
        // Intel Macs: on the processor. The model's weights are BF16, which
        // llama.cpp's Metal code for Intel Macs has no kernels for (and
        // their Intel and AMD GPUs can't do); it aborts on the first batch.
        mp.n_gpu_layers = 0
        #else
        mp.n_gpu_layers = -1  // every layer on the GPU
        #endif
        guard let m = llama_model_load_from_file(modelPath, mp) else {
            throw Failure(description: "couldn't load the model at \(modelPath)")
        }
        var cp = llama_context_default_params()
        cp.n_ctx = UInt32(maxTokens)
        cp.n_batch = UInt32(maxTokens)
        cp.n_ubatch = UInt32(maxTokens)  // a whole input has to fit in one pass
        cp.n_seq_max = UInt32(maxSeqs)
        cp.kv_unified = true             // the sequences share the 2,048 tokens
        cp.embeddings = true
        #if arch(x86_64)
        cp.offload_kqv = false
        cp.op_offload = false
        #endif
        guard let c = llama_init_from_model(m, cp) else {
            llama_model_free(m)
            throw Failure(description: "couldn't create a llama.cpp context")
        }
        model = m
        ctx = c
        vocab = llama_model_get_vocab(m)
        let out = Int(llama_model_n_embd_out(m))
        width = out > 0 ? out : Int(llama_model_n_embd(m))
        encodeOnly = llama_model_has_encoder(m) && !llama_model_has_decoder(m)
    }

    deinit {
        llama_free(ctx)
        llama_model_free(model)
    }

    var dimensions: Int { width }

    func tokenize(_ text: String) -> [llama_token] {
        let bytes = Int32(text.utf8.count)
        var tokens = [llama_token](repeating: 0, count: Int(bytes) + 8)
        var n = text.withCString { s in
            tokens.withUnsafeMutableBufferPointer { b in
                llama_tokenize(vocab, s, bytes, b.baseAddress, Int32(b.count), true, true)
            }
        }
        if n < 0 {  // too small: -n is the size it needs
            tokens = [llama_token](repeating: 0, count: Int(-n))
            n = text.withCString { s in
                tokens.withUnsafeMutableBufferPointer { b in
                    llama_tokenize(vocab, s, bytes, b.baseAddress, Int32(b.count), true, true)
                }
            }
        }
        return Array(tokens.prefix(max(0, min(Int(n), maxTokens))))
    }

    /// One unit-length vector per text, in order.
    func embed(_ texts: [String]) throws -> [[Float]] {
        let tokens = texts.map(tokenize)
        var out = [[Float]](repeating: [], count: texts.count)
        guard let batch = llama_batch_ext_init(ctx) else {
            throw Failure(description: "couldn't allocate a batch")
        }
        defer { llama_batch_ext_free(batch) }

        var next = 0
        while next < tokens.count {
            // Fill one pass with as many whole inputs as fit.
            llama_batch_ext_clear(batch)
            var members: [Int] = []
            var used = 0
            while next < tokens.count, members.count < maxSeqs,
                  members.isEmpty || used + tokens[next].count <= maxTokens {
                let seq = llama_seq_id(members.count)
                for (p, t) in tokens[next].enumerated() {
                    let idx = llama_batch_ext_add_token(batch, seq, t)
                    guard idx >= 0 else { throw Failure(description: "batch add failed (\(idx))") }
                    var pos = llama_pos(p)
                    _ = llama_batch_ext_set_pos(batch, idx, &pos)
                    _ = llama_batch_ext_set_output_embd(batch, idx, true)
                }
                used += tokens[next].count
                members.append(next)
                next += 1
            }
            if let mem = llama_get_memory(ctx) {
                llama_memory_clear(mem, true)
            }
            let rc = llama_process(ctx, encodeOnly ? LLAMA_PROCESS_TYPE_ENCODE : LLAMA_PROCESS_TYPE_DECODE, batch)
            guard rc == 0 else { throw Failure(description: "llama_process returned \(rc)") }
            for (seq, i) in members.enumerated() {
                guard let e = llama_get_embeddings_seq(ctx, llama_seq_id(seq)) else {
                    throw Failure(description: "no embedding for input \(i)")
                }
                var v = Array(UnsafeBufferPointer(start: e, count: width))
                let norm = sqrt(v.reduce(0) { $0 + $1 * $1 })
                if norm > 0 { v = v.map { $0 / norm } }
                out[i] = v
            }
        }
        return out
    }
}
