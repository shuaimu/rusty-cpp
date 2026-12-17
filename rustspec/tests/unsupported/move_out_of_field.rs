struct D {
    id: i32,
}

struct P {
    a: D,
    b: D,
}

fn main() {
    let p = P { a: D { id: 1 }, b: D { id: 2 } };
    let a = p.a;
    println!("{}", a.id);
}
