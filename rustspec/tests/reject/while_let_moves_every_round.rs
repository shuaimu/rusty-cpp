struct D {
    id: i32,
}

enum E {
    A(D),
    B,
}

fn main() {
    let e = E::A(D { id: 1 });
    let mut i = 0;
    while let E::A(d) = e {
        i += 1;
        if i > 2 {
            break;
        }
    }
}
