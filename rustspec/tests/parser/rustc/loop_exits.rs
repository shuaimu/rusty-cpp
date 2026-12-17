// Loops, `break`, `continue`, `return` and compound assignment: where each one
// ends, and how tightly it binds.
struct P {
    a: i64,
    b: Box<i64>,
}

fn count(n: i64) -> i64 {
    let mut i: i64 = 0;
    let mut s: i64 = 0;
    loop {
        i += 1;
        if i > n { break }
        if i % 2 == 0 { continue; }
        s += i * 10;
        s -= 1
    }
    s
}

fn bounds(a: i64, b: i64) -> i64 {
    let mut t: i64 = 0;
    for i in a..b {
        t += i;
    }
    for i in a + 1..b * 2 - 3 { t *= 2; t %= 1000; t += i }
    for _ in { a }..b {
        t -= 1;
    }
    for j in -2..if a > 0 { 3 } else { 1 } { t += j; }
    for mut k in a..({ b } - 1) { k *= 3; t += k }
    for i in -b..-a { t -= i }
    for i in 5..2 { t += 1000 * i }
    t
}

fn first_square(n: i64) -> i64 {
    let mut i: i64 = 0;
    while i < 100 {
        if i * i >= n {
            return i;
        }
        i += 1;
    }
    return -1
}

// `return` takes a whole expression, `- 1` included.
fn ret_prec(c: bool) -> i64 {
    if c {
        return if c { 1 } else { 2 } - 1;
    }
    return - 1
}

fn ret_block(c: bool) -> i64 {
    if c { return { 10 } * 2 }
    0
}

fn ret_unit(x: i64) {
    if x > 0 {
        println!("{}", x);
        return;
    }
    println!("{}", -x);
    return
}

fn ret_arm(x: i64) -> i64 {
    match x {
        0 => return 100,
        1 => return { 7 } + 1,
        _ => {}
    }
    x * 2
}

fn compound() -> i64 {
    let mut x: i64 = 7;
    x += 3;
    x -= 1;
    x *= 4;
    x /= 3;
    x %= 5;
    let mut y: i64 = 2;
    y += { 5 } - 1;
    y *= if x > 1 { 2 } else { 3 } + 1;
    x += y;
    let mut z: i64 = 1;
    let u = z += 2;
    z *= match u { _ => 5 - 1 };
    x - z
}

fn places() -> i64 {
    let mut p = P { a: 1, b: Box::new(2) };
    p.a += 10;
    *p.b *= 3;
    let mut bp = Box::new(P { a: 4, b: Box::new(5) });
    (*bp).a -= 1;
    bp.a += 100;
    *bp.b %= 3;
    *(*bp).b += -1;
    p.a + *p.b + bp.a + *bp.b
}

fn nested() -> i64 {
    let mut out: i64 = 0;
    let mut i: i64 = 0;
    while i < 4 {
        i += 1;
        let mut j: i64 = 0;
        loop {
            j += 1;
            if j > i { break; }
            if (i + j) % 3 == 0 { continue }
            out += i * j;
        }
    }
    out
}

fn while_block_cond() -> i64 {
    let mut n: i64 = 0;
    while { n += 1; n < 5 } {}
    n
}

fn break_paren() -> i64 {
    let mut n: i64 = 0;
    loop {
        n += 1;
        if n == 3 { (break) }
    }
    loop { break } - 1;
    n
}

fn loop_values() -> i64 {
    let mut n: i64 = 0;
    let u: () = loop { n += 1; if n > 2 { break; } };
    let w: () = while n < 6 { n += 2 };
    let v: () = for i in 0..n { n += i };
    match u { _ => n }
}

fn main() {
    println!("{}", count(7));
    println!("{}", bounds(2, 6));
    println!("{}", first_square(50));
    println!("{}", first_square(100000));
    println!("{}", ret_prec(true));
    println!("{}", ret_prec(false));
    println!("{}", ret_block(true));
    println!("{}", ret_block(false));
    ret_unit(3);
    ret_unit(-4);
    println!("{}", ret_arm(0));
    println!("{}", ret_arm(1));
    println!("{}", ret_arm(5));
    println!("{}", compound());
    println!("{}", places());
    println!("{}", nested());
    println!("{}", while_block_cond());
    println!("{}", break_paren());
    println!("{}", loop_values());
}
