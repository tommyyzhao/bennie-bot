// The two rankers behind search. Both are built in memory from the logs and
// notes and grow one document at a time, so a turn never re-indexes the corpus.
// A document is identified by its position in `Memory.docs`.

// Words are runs of letters or digits; each emoji is a word of its own.
const WORD = baml.regex.new(`[\\p{L}\\p{N}]+|\\p{Extended_Pictographic}`) catch (e) {
    baml.regex.Error => baml.sys.panic(`word pattern: ${e}`),
};

// Anything that is neither a word character nor an emoji.
const GAP = baml.regex.new(`[^\\p{L}\\p{N}\\p{Extended_Pictographic}]+`) catch (e) {
    baml.regex.Error => baml.sys.panic(`gap pattern: ${e}`),
};

/// Splitting first and matching only the rare pieces that hold an emoji
/// allocates a fraction of what matching every word does.
function words(text: string) -> string[] {
    GAP.split(text.to_lower_case()).flat_map((piece) -> {
        if (!piece) {
            []
        } else if (piece.is_alphanumeric()) {
            [piece]
        } else {
            WORD.match_all(piece).map((m) -> { m.text })
        }
    })
}

class Postings {
    docs: int[],
    tfs: int[],
}

class Scored {
    doc: int,
    score: float,
}

const QUERY_TERMS = 8;

/// Okapi BM25 over an inverted index. No stemming and no stopwords, so a rare
/// name or number matches exactly.
class Bm25 {
    post: map<string, Postings>,
    lens: int[],
    total: int,

    function new() -> Self {
        Bm25 {
            post: {},
            lens: [],
            total: 0,
        }
    }

    /// Indexes the next document. Its number is the count of documents before it.
    function add(self, text: string) -> void {
        let doc = self.lens.length();
        let toks = words(text);
        for (let t in toks) {
            let p = self.post.get(t);
            if (!p) {
                self.post.set(t, Postings {
                    docs: [doc],
                    tfs: [1],
                });
                continue;
            }
            // Documents arrive in order, so a repeat of a word is always the last posting.
            let last = p.docs.length() - 1;
            if (p.docs[last] == doc) {
                p.tfs[last] += 1;
            } else {
                p.docs.push(doc);
                p.tfs.push(1);
            }
        }
        self.lens.push(toks.length());
        self.total += toks.length();
    }

    /// The `k` best documents for `query` among those `keep` admits.
    function top(self, query: string, k: int, keep: (int) -> bool throws never) -> int[] {
        let n = self.lens.length();
        if (n == 0) {
            return [];
        }
        let avg = self.total * 1.0 / n;
        // Each word once, and only the rarest: a common word costs a pass over
        // most of the corpus and settles nothing.
        let asked: map<string, Postings> = {};
        for (let t in words(query)) {
            let p = self.post.get(t);
            if (p) {
                asked.set(t, p);
            }
        }
        let rarest = asked
            .keys()
            .filter_map((t) -> { asked.get(t) })
            .sort_by_key((p) -> { p.docs.length() })
            .slice(0, QUERY_TERMS);
        let scores: map<int, float> = {};
        for (let p in rarest) {
            let df = p.docs.length();
            let idf = (1.0 + (n - df + 0.5) / (df + 0.5)).ln();
            let i = 0;
            while (i < df) {
                let d = p.docs[i];
                let tf = p.tfs[i] * 1.0;
                let s = idf * tf * 2.2 / (tf + 1.2 * (0.25 + 0.75 * self.lens[d] / avg));
                scores.set(d, (scores.get(d) ?? 0.0) + s);
                i += 1;
            }
        }
        best(
            scores.keys().filter(keep).map((d) -> {
                Scored {
                    doc: d,
                    score: scores.get(d) ?? 0.0,
                }
            }),
            k,
        )
    }
}

/// The `k` highest scores, best first.
function best(scored: Scored[], k: int) -> int[] {
    scored
        .sort_by_key((s) -> { 0.0 - s.score })
        .slice(0, k)
        .map((s) -> { s.doc })
}

// 512 sign bits in 32-bit words: the layout measured fastest for a full scan.
const WORDS = 16;

const BITS = WORDS * 32;

/// Sign bits of the first 512 dimensions. Matryoshka-trained models put most
/// of the meaning there; a shorter vector is padded with zeros.
function quantize(embedding: float[]) -> int[] {
    baml.Array.generate(WORDS, (w) -> {
        baml.Array.generate(32, (b) -> {
            if ((embedding.at(w * 32 + b) ?? 0.0) > 0.0) {
                1 << b
            } else {
                0
            }
        })
        .reduce((a, x) -> { a | x }, 0)
    })
}

/// Binary-quantized vectors, one row per embedded document, scanned by
/// Hamming distance.
class Vectors {
    words: int[],
    owners: int[],

    function new() -> Self {
        Vectors {
            words: [],
            owners: [],
        }
    }

    function add(self, doc: int, bits: int[]) -> void {
        for (let w in bits) {
            self.words.push(w);
        }
        self.owners.push(doc);
    }

    /// The `k` documents nearest `query` among those `keep` admits,
    /// within Hamming distance `max_distance`.
    function top(
        self,
        query: int[],
        k: int,
        keep: (int) -> bool throws never,
        max_distance: int = BITS,
    ) -> int[] {
        if (k <= 0) {
            return [];
        }
        let rows = self.owners.length();
        let near: Scored[] = [];
        let worst = max_distance + 1.0;
        let r = 0;
        while (r < rows) {
            let base = r * WORDS;
            let d = 0;
            let j = 0;
            while (j < WORDS) {
                d += (query[j] ^ self.words[base + j]).count_ones();
                j += 1;
            }
            // Keeping only a short list keeps the scan linear.
            if (
                d <= max_distance && (d * 1.0 < worst || near.length() < k) && keep(self.owners[r])
            ) {
                near.push(Scored {
                    doc: self.owners[r],
                    score: 0.0 - d,
                });
                if (near.length() > k * 4) {
                    near = near.sort_by_key((s) -> { 0.0 - s.score }).slice(0, k);
                    worst = 0 - (near.at(k - 1)?.score ?? 0.0);
                }
            }
            r += 1;
        }
        best(near, k)
    }
}

class EmbeddingRow {
    embedding: float[],
    index: int,
}

class EmbeddingReply {
    data: EmbeddingRow[],
}

class EmbeddingRequest {
    model: string,
    input: string[],
}

class EmbeddingsRefused {
    status: int,

    implements baml.ToString {
        function to_string(self) -> string {
            `embeddings endpoint answered ${self.status}`
        }
    }
}

// About a 2000-token context even when every character is its own token.
const EMBED_CHARS = 1500;

/// An OpenAI-compatible embeddings endpoint.
class Embedder {
    config: root.core.EmbeddingsConfig,

    /// Quantized vectors for `texts`, in order. `prefix` is the model's
    /// query or document prefix.
    function embed(self, texts: string[], prefix: string, timeout: baml.time.Duration) -> int[][] {
        let body = baml.json.stringify(EmbeddingRequest {
            model: self.config.model,
            // One text over the model's context would fail its whole batch,
            // and the batch would be retried forever.
            input: texts.map((t) -> { `${prefix}${t.slice(0, EMBED_CHARS)}` }),
        });
        let response = baml.http.send(
            baml.http.Request.from_url(self.config.url)
                .set_method("POST")
                .set_headers({ "content-type": "application/json" })
                .set_body(body),
            timeout = timeout,
        );
        if (!response.ok()) {
            throw EmbeddingsRefused {
                status: response.status_code,
            };
        }
        baml.json
            .decode<EmbeddingReply>(response.text())
            .data.sort_by_key((row) -> { row.index })
            .map((row) -> { quantize(row.embedding) })
    }
}
