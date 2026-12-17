struct D {
    id: i32,
}

fn main() {
    let mut d = D { id: 1 };
    for i in 0..3 {
        let e = d;
        if i == 1 {
            continue;
        }
        d = D { id: i };
    }
}
