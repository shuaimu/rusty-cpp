struct A {
    x: i32,
}

struct B {
    a: A,
    bx: Box<A>,
}

struct C {
    b: B,
}

fn main() {
    let mut c = C { b: B { a: A { x: 1 }, bx: Box::new(A { x: 2 }) } };
    c.b.a.x = c.b.bx.x + 10;
    c.b.bx.x = c.b.a.x * 2;
    *c.b.bx = A { x: c.b.bx.x + 1 };
    println!("{}", c.b.a.x);
    println!("{}", c.b.bx.x);
}
