struct D {
    id: i32,
}

enum E {
    A(D, D),
    B,
}

fn main() {
    let e = E::A(D { id: 1 }, D { id: 2 });
    match e {
        E::A(d, _) => println!("{}", 1),
        E::B => println!("{}", 2),
    }
    let f = e;
}
