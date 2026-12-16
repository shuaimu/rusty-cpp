// Tricky precedence and associativity. Each line prints a value that a
// different reading would change. Compared with rustc through the explicit
// (fully parenthesized) form of our tree.
struct P {
    x: i64,
    y: Box<i64>,
}

struct Q {
    p: P,
    b: Box<P>,
}

fn id(x: i64) -> i64 {
    x
}

fn main() {
    let a: i64 = 7;
    let b: i64 = -3;
    let c: i64 = 12;
    let t = true;
    let f = false;
    let pp = P { x: 4, y: Box::new(10) };
    let q = Q { p: P { x: 1, y: Box::new(2) }, b: Box::new(P { x: 3, y: Box::new(5) }) };
    let bb: Box<Box<i64>>= Box::new(Box::new(6));
    println!("{}", a - b - c);
    println!("{}", a - (b - c));
    println!("{}", a + b * c - a / b);
    println!("{}", a / b * c);
    println!("{}", c / a % b);
    println!("{}", c % a * b);
    println!("{}", c - a - b - 1 - -1);
    println!("{}", -a * b);
    println!("{}", -pp.x * 2);
    println!("{}", -*pp.y + 1);
    println!("{}", *q.b.y - q.b.x);
    println!("{}", (*q.b).x * q.p.x);
    println!("{}", -*q.b.y * -q.p.x);
    println!("{}", **bb - -5);
    println!("{}", a--5);
    println!("{}", a- -5*2);
    println!("{}", - 5 % 3);
    println!("{}", -5 % 3);
    println!("{}", -(5) % 3);
    println!("{}", -(5 % 3));
    println!("{}", -c / -5);
    println!("{}", - - -a);
    println!("{}", 2 * -a - 3 * -b);
    println!("{}", !t && f);
    println!("{}", !(t && f));
    println!("{}", t || f && f);
    println!("{}", (t || f) && f);
    println!("{}", f && f || t);
    println!("{}", f && (f || t));
    println!("{}", !f == f);
    println!("{}", !(f == f));
    println!("{}", (a < b) == f);
    println!("{}", a + 1 < c * 2 && !(b > 0) || c == 12);
    println!("{}", a + 1 >= c - 5 || f);
    println!("{}", a + if t { 1 } else { 2 } * 10);
    println!("{}", if t { 1 } else { 2 } * 10 + a);
    println!("{}", { a } - 1);
    println!("{}", -{ a } - 1);
    println!("{}", { a } * { b } - { c });
    println!("{}", id(a) * -id(b));
    println!("{}", if a > b { a } else if b > c { b } else { c } - 100);
    println!("{}", if if t { f } else { t } { 1 } else { 2 });
    println!("{}", if { t } == f { 1 } else { 2 });
    println!("{}", if a - 7 == 0 { b } else { c } % 2);
    println!("{}", 10 - { let z = 3; z * z } - 1);
    let x = { 1 } - 1;
    println!("{}", x);
    let y = if f { 10 } else { 20 } + 1;
    println!("{}", y);
    let z = if f { 10 } else if t { 30 } else { 20 } * 2;
    println!("{}", z);
    let mut m: i64 = 0;
    let mut n: () = ();
    n = m = 5;
    println!("{}", m);
    m = -m * 2 + -3 % 2;
    println!("{}", m);
    (m) = 1 + (m);
    println!("{}", m);
    println!("{}", (m = 3) == n);
    println!("{}", m);
    println!("{}", 1_000 + 2_0 * 0_3);
    println!("{}", 255u8 / 2u8 + 1_u8);
    println!("{}", 4_000_000_000u64 - 1);
    println!("{}", -9_223_372_036_854_775_808i64);
    println!("{}", -2147483648);
    println!("{}", 2147483647 + 0);
    println!("{}", 9223372036854775807);
}
