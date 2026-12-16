struct S {
    v: i32,
}

// Field access goes through any number of boxes without writing `*`.
fn main() {
    let mut bb = Box::new(Box::new(S { v: 1 }));
    println!("{}", bb.v);
    bb.v = 2;
    println!("{}", (**bb).v);
    let mut n = Box::new(Box::new(5));
    **n = 6;
    println!("{}", **n);
}
