// Enums, `match`, `if let` and `while let`; where a match arm ends.
enum E {
    A,
    B(i64),
    C(i64, bool),
}

enum List {
    Nil,
    Cons(i64, Box<List>),
}

enum Unit {}

enum Shape { Dot, Line(i64,), Rect(i64, i64,), }

fn mk(n: i64) -> E {
    if n > 0 { E::B(n) } else if n < 0 { E::C(n, n < -5) } else { E::A }
}

fn val(e: E) -> i64 {
    match e {
        E::A => 0,
        E::B(x) => x,
        E::C(x, b) => if b { -x } else { x },
    }
}

// After a block-like arm body the comma is optional, and the arm ends there:
// `{ 10 } - 1 => 5` is the arm `{ 10 }` and then an arm for `-1`.
fn arms(x: i64) -> i64 {
    match x {
        1 => { 10 } - 1 => 5,
        2 => if x > 0 { 20 } else { 30 }
        3 => match x { _ => 7 }
        4 => loop { return 44 }
        -4 => { 40 },
        - 5 => 50,
        6 => ({ 60 } - 1),
        7 => -{ 70 },
        _ => 0
    }
}

fn arms_unit(x: i64) -> i64 {
    let mut r: i64 = 0;
    match x {
        4 => loop { r += 1; if r > 3 { break } }
        5 => while r < 5 { r += 2 }
        6 => for i in 0..x { r += i }
        _ => r = -1,
    }
    r
}

fn if_let(e: E) -> i64 {
    if let E::B(x) = e { x * 2 } else { -1 }
}

fn chain(e: E, f: E) -> i64 {
    if let E::A = e {
        1
    } else if let E::C(y, _) = f {
        y
    } else if let E::B(mut z) = f {
        z += 100;
        z
    } else {
        4
    }
}

fn no_else(e: E) -> i64 {
    let mut r: i64 = 0;
    if let E::C(_, mut b) = e { b = !b; if b { r = 1 } else { r = 2 } }
    if let E::A = e {} else { r += 10 }
    r
}

fn while_let(n: i64) -> i64 {
    let mut k: i64 = n;
    let mut acc: i64 = 0;
    while let E::B(x) = mk(k) {
        acc += x;
        k -= 2;
        if acc > 1000 { break }
    }
    while let E::C(x, _) = mk(-k) {
        if x == -3 { k -= 5; continue }
        k += 10;
    }
    acc * 1000 + k
}

fn sum(l: List) -> i64 {
    match l {
        List::Nil => 0,
        List::Cons(x, rest) => x + sum(*rest),
    }
}

fn build(n: i64) -> List {
    if n == 0 { List::Nil } else { List::Cons(n, Box::new(build(n - 1))) }
}

fn length(l: List) -> i64 {
    let mut cur = l;
    let mut n: i64 = 0;
    while let List::Cons(_, next) = cur {
        cur = *next;
        n += 1;
    }
    n
}

fn scrutinees(x: i64) -> i64 {
    let a = match x + 1 { 3 => 1, _ => 2 };
    let b = match E::B(4) { E::B(v) => v, _ => 0 };
    let c = match { x } { 2 => 10, _ => 20 };
    let d = match mk(x) { E::A => 0, E::B(_) => 1, E::C(_, _) => 2 };
    let e = if let E::B(v) = E::B(x * 3) { v } else { 0 };
    a + b + c + d + e
}

fn stmt_match(x: i64) -> i64 {
    let mut r: i64 = 0;
    match x { 1 => r = 10, _ => {} }
    match x { 2 => { r += 1 } _ => r -= 1 }
    match x { _ => {} } - 1;
    if let E::A = mk(x) { r *= 3 } -1;
    r
}

fn shapes(s: Shape) -> i64 {
    match s {
        Shape::Dot => 0,
        Shape::Line(n) => n,
        Shape::Rect(w, h) => w * h,
    }
}

fn never(u: Unit) -> i64 {
    match u {}
}

fn main() {
    println!("{}", val(E::A));
    println!("{}", val(mk(5)));
    println!("{}", val(mk(-9)));
    println!("{}", val(E::C(3, false)));
    let mut i: i64 = -6;
    while i < 9 {
        println!("{}", arms(i));
        i += 1;
    }
    println!("{}", arms_unit(4));
    println!("{}", arms_unit(5));
    println!("{}", arms_unit(6));
    println!("{}", arms_unit(7));
    println!("{}", if_let(E::B(21)));
    println!("{}", if_let(E::A));
    println!("{}", chain(E::A, E::A));
    println!("{}", chain(E::B(1), E::C(-7, true)));
    println!("{}", chain(E::B(1), E::B(2)));
    println!("{}", chain(E::B(1), E::A));
    println!("{}", no_else(E::C(1, false)));
    println!("{}", no_else(E::C(1, true)));
    println!("{}", no_else(E::A));
    println!("{}", while_let(9));
    println!("{}", sum(build(4)));
    println!("{}", length(build(6)));
    println!("{}", scrutinees(1));
    println!("{}", scrutinees(-2));
    println!("{}", stmt_match(1));
    println!("{}", stmt_match(2));
    println!("{}", stmt_match(0));
    println!("{}", shapes(Shape::Rect(3, 4)) + shapes(Shape::Line(2)) + shapes(Shape::Dot));
}
