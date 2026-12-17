struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

enum E {
    A(D),
    B(i32),
    C,
}

fn make(k: i32) -> E {
    if k == 0 {
        E::A(D { id: 7 })
    } else if k == 1 {
        E::B(8)
    } else {
        E::C
    }
}

fn main() {
    let mut k = 0;
    while k < 3 {
        let v = match make(k) {
            E::A(d) => d.id,
            _ => 0,
        };
        println!("{}", v);
        k += 1;
    }
}
