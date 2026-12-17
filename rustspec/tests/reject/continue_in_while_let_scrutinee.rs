enum E {
    A,
    B,
}

fn main() {
    let mut i = 0;
    loop {
        i += 1;
        if i > 3 {
            break;
        }
        while let E::A = {
            continue;
            E::B
        } {
            println!("{}", 1);
        }
    }
}
