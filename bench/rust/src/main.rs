//! Benchmarks Rust's `BTreeMap` with the same workloads as
//! `bench/bench_btree.mojo`. Prints `<map> <workload> <n> <ns per op>`.

use std::collections::BTreeMap;
use std::hint::black_box;
use std::time::Instant;

struct SplitMix64(u64);

impl SplitMix64 {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E3779B97F4A7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58476D1CE4E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D049BB133111EB);
        z ^ (z >> 31)
    }
}

fn random_keys(n: usize, seed: u64) -> Vec<i64> {
    let mut rng = SplitMix64(seed);
    (0..n).map(|_| ((rng.next() >> 1) as i64) & !1).collect()
}

fn permutation(n: usize, seed: u64) -> Vec<usize> {
    let mut rng = SplitMix64(seed);
    let mut p: Vec<usize> = (0..n).collect();
    for i in (1..n).rev() {
        let j = (rng.next() % (i as u64 + 1)) as usize;
        p.swap(i, j);
    }
    p
}

fn reps_for(n: usize) -> usize {
    (2_000_000 / n).clamp(3, 50)
}

fn report(workload: &str, n: usize, best_ns: u128, ops: usize) {
    println!("rust {} {} {}", workload, n, best_ns as f64 / ops as f64);
}

fn best_of(reps: usize, mut f: impl FnMut() -> u128) -> u128 {
    (0..reps).map(|_| f()).min().unwrap()
}

fn bench_int(n: usize) {
    let keys = random_keys(n, 42);
    let order = permutation(n, 7);
    let reps = reps_for(n);

    let b = best_of(reps, || {
        let t0 = Instant::now();
        let mut m = BTreeMap::new();
        for i in 0..n {
            m.insert(keys[i], i as i64);
        }
        let t = t0.elapsed().as_nanos();
        black_box(&m);
        t
    });
    report("insert_random", n, b, n);

    let b = best_of(reps, || {
        let t0 = Instant::now();
        let mut m = BTreeMap::new();
        for i in 0..n {
            m.insert(i as i64, i as i64);
        }
        let t = t0.elapsed().as_nanos();
        black_box(&m);
        t
    });
    report("insert_seq", n, b, n);

    let mut m = BTreeMap::new();
    for i in 0..n {
        m.insert(keys[i], i as i64);
    }

    let b = best_of(reps, || {
        let mut sum = 0i64;
        let t0 = Instant::now();
        for i in 0..n {
            if let Some(v) = m.get(&keys[order[i]]) {
                sum += *v;
            }
        }
        let t = t0.elapsed().as_nanos();
        black_box(sum);
        t
    });
    report("get_hit", n, b, n);

    let b = best_of(reps, || {
        let mut found = 0usize;
        let t0 = Instant::now();
        for i in 0..n {
            if m.contains_key(&(keys[order[i]] + 1)) {
                found += 1;
            }
        }
        let t = t0.elapsed().as_nanos();
        black_box(found);
        t
    });
    report("get_miss", n, b, n);

    let b = best_of(reps, || {
        let mut sum = 0i64;
        let t0 = Instant::now();
        for (_, v) in m.iter() {
            sum += *v;
        }
        let t = t0.elapsed().as_nanos();
        black_box(sum);
        t
    });
    report("iter", n, b, n);

    let b = best_of(reps, || {
        let mut sum = 0i64;
        let t0 = Instant::now();
        for q in 0..1000 {
            for (_, v) in m.range(keys[order[q % n]]..).take(100) {
                sum += *v;
            }
        }
        let t = t0.elapsed().as_nanos();
        black_box(sum);
        t
    });
    report("range100", n, b, 1000);

    let b = best_of(reps, || {
        let mut c = m.clone();
        let t0 = Instant::now();
        for i in 0..n {
            c.remove(&keys[order[i]]);
        }
        let t = t0.elapsed().as_nanos();
        black_box(&c);
        t
    });
    report("remove_random", n, b, n);

    let b = best_of(reps, || {
        let mut c = m.clone();
        let t0 = Instant::now();
        while c.pop_first().is_some() {}
        let t = t0.elapsed().as_nanos();
        black_box(&c);
        t
    });
    report("pop_first", n, b, n);

    let b = best_of(reps, || {
        let t0 = Instant::now();
        let c = m.clone();
        let t = t0.elapsed().as_nanos();
        black_box(&c);
        t
    });
    report("clone", n, b, n);
}

fn bench_string(n: usize) {
    let ints = random_keys(n, 43);
    let keys: Vec<String> = ints.iter().map(|k| format!("key-{}", k)).collect();
    let order = permutation(n, 8);
    let reps = reps_for(n);

    let b = best_of(reps, || {
        let copies = keys.clone();
        let t0 = Instant::now();
        let mut m = BTreeMap::new();
        for (i, k) in copies.into_iter().enumerate() {
            m.insert(k, i as i64);
        }
        let t = t0.elapsed().as_nanos();
        black_box(&m);
        t
    });
    report("str_insert", n, b, n);

    let mut m = BTreeMap::new();
    for i in 0..n {
        m.insert(keys[i].clone(), i as i64);
    }
    let b = best_of(reps, || {
        let mut sum = 0i64;
        let t0 = Instant::now();
        for i in 0..n {
            if let Some(v) = m.get(&keys[order[i]]) {
                sum += *v;
            }
        }
        let t = t0.elapsed().as_nanos();
        black_box(sum);
        t
    });
    report("str_get_hit", n, b, n);
}

fn main() {
    let mode = std::env::args().nth(1).unwrap_or_else(|| "full".into());
    let sizes: Vec<usize> = if mode == "quick" {
        vec![1_000, 100_000]
    } else if mode == "sweep" {
        vec![1_000, 100_000, 1_000_000]
    } else {
        vec![100, 1_000, 10_000, 100_000, 1_000_000, 10_000_000]
    };
    for &n in &sizes {
        bench_int(n);
        if n <= 1_000_000 {
            bench_string(n);
        }
    }
}
