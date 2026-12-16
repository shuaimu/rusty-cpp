// rustc's statement rules: a statement that starts with `{ .. }` or `if`
// ends there; with `;` its value is discarded; at the end it is the tail.
fn f() -> i64 {
    let mut r: i64 = 0;
    if r == 0 { r = 1 } else { r = 2 }
    { r = r + 10; }
    if r > 5 { 3 } else { 4 };
    { 7 };
    -5;
    r
}

fn g() -> i64 {
    let a: i64 = 3;
    if a > 0 { println!("{}", 1) } else { println!("{}", 2) }
    -a
}

fn h() -> i64 {
    { 1 };
    { 2 }
}

fn k() -> i64 {
    let v = { 5 } * 2;
    v
}

fn k2() -> i64 {
    ({ 5 }) - 1
}

fn k3() -> bool {
    let t = true;
    if t { }
    !t
}

fn k4() -> i64 {
    let b: Box<i64> = Box::new(4);
    if true {}
    *b
}

fn k5() -> i64 {
    let mut x: i64 = 1;
    { x = x * 3 }
    {}
    if x > 2 { x = x + 1 }
    if false {} else { x = -x }
    x
}

fn k6() -> i64 {
    if true { 8 } else { 9 }
}

fn k7() -> i64 {
    let t = true;
    if t { 1 } else if !t { 2 } else { 3 }
}

fn k8() -> i64 {
    {
        {
            5
        }
    }
}

fn k9() -> () {
    if true { println!("{}", 9) };;
    ;
}

fn main() {
    println!("{}", f());
    println!("{}", g());
    println!("{}", h());
    println!("{}", k());
    println!("{}", k2());
    println!("{}", k3());
    println!("{}", k4());
    println!("{}", k5());
    println!("{}", k6());
    println!("{}", k7());
    println!("{}", k8());
    k9();
}
