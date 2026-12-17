// Loops in the milestone 2 subset: `loop`, `while`, `for` over `a..b`,
// `break`, `continue`, `return` with and without a value, and compound
// assignment to variables, fields and boxes. Loop bounds have a type that does
// not need inference from later uses.
struct Counter {
    n: i64,
    total: Box<i64>,
}

fn triangle(n: i64) -> i64 {
    let mut t: i64 = 0;
    for i in 1..n + 1 {
        t += i;
    }
    t
}

fn first_multiple(k: i64, limit: i64) -> i64 {
    let mut i: i64 = 1;
    loop {
        if i > limit {
            return -1;
        }
        if i % k == 0 {
            break;
        }
        i += 1;
    }
    i
}

fn skip_odd(n: i64) -> i64 {
    let mut s: i64 = 0;
    let mut i: i64 = 0;
    while i < n {
        i += 1;
        if i % 2 == 1 {
            continue;
        }
        s += i;
    }
    s
}

fn nested(n: i64) -> i64 {
    let mut c: i64 = 0;
    for i in 0..n {
        for j in 0..i {
            if j == 3 {
                break;
            }
            c += i * j;
        }
    }
    c
}

fn early(x: i64) -> i64 {
    if x < 0 {
        return 0;
    }
    let mut y = x;
    y *= 3;
    y -= 1;
    y /= 2;
    y %= 7;
    return y
}

fn say(n: i64) {
    if n == 0 {
        return;
    }
    println!("{}", n);
}

fn count_box() -> i64 {
    let mut c = Counter { n: 0, total: Box::new(0) };
    while c.n < 5 {
        c.n += 1;
        *c.total += c.n * 10;
    }
    *c.total
}

fn mut_binder() -> i64 {
    let mut s: i64 = 0;
    for mut i in 0..4i64 {
        i *= 2;
        s += i;
    }
    s
}

fn repeat(n: i64) -> i64 {
    let mut c: i64 = 0;
    for _ in 0..n { c += 1 }
    c
}

fn negatives() -> i64 {
    let zero: i64 = 0;
    let mut p: i64 = 1;
    for i in -3..zero {
        p *= i;
    }
    for i in 5..zero + 2 {
        p += 1000 * i;
    }
    p
}

fn match_in_loop(n: i64) -> i64 {
    let mut s: i64 = 0;
    let mut i: i64 = 0;
    loop {
        i += 1;
        match i % 4 {
            0 => continue,
            3 => { s += 100; }
            _ => if i > n { break } else { s += i }
        }
    }
    s
}

fn overflow() -> u8 {
    let mut x: u8 = 250;
    for _ in 0..10i32 {
        x += 1;
    }
    x
}

fn main() {
    println!("{}", triangle(10));
    println!("{}", first_multiple(7, 100));
    println!("{}", first_multiple(7, 5));
    println!("{}", skip_odd(9));
    println!("{}", nested(6));
    println!("{}", early(-5));
    println!("{}", early(20));
    say(0);
    say(4);
    println!("{}", count_box());
    println!("{}", mut_binder());
    println!("{}", repeat(3));
    println!("{}", negatives());
    println!("{}", match_in_loop(9));
    println!("{}", overflow());
}
