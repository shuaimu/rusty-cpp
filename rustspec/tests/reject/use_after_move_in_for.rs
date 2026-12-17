struct D {
    id: i32,
}

fn main() {
    let d = D { id: 1 };
    for i in 0..2 {
        let e = d;
    }
}
