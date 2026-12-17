struct D {
    id: i32,
}

enum E {
    A(D),
}

fn main() {
    let d = D { id: 1 };
    let a = E::A(d);
    let b = E::A(d);
}
