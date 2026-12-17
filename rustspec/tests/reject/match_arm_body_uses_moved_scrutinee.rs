struct D {
    id: i32,
}

enum E {
    A(D),
    B,
}

fn main() {
    let e = E::A(D { id: 1 });
    match e {
        E::A(d) => {
            let f = e;
        }
        E::B => {}
    }
}
