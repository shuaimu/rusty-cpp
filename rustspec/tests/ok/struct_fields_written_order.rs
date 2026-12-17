struct P {
    a: i32,
    b: i32,
    c: i32,
}

fn say(x: i32) -> i32 {
    println!("{}", x);
    x
}

// Field initializers are evaluated in the order written.
fn main() {
    let p = P { c: say(3), a: say(1), b: say(2) };
    println!("{}", p.a * 100 + p.b * 10 + p.c);
}
