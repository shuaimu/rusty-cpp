struct D {
    id: i32,
}

fn main() {
    let d = D { id: 1 };
    let mut i = 0;
    loop {
        i += 1;
        if i == 2 {
            let e = d;
            break;
        }
        if i == 3 {
            break;
        }
    }
    let f = d;
}
