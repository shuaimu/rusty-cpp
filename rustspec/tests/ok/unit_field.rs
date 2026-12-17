struct S {
    u: (),
    a: i32,
}

fn main() {
    let s = S { u: (), a: 1 };
    let t = s.u;
    println!("{}", s.a);
}
