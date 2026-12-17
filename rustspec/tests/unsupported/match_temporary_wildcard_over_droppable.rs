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
    B,
}

fn main() {
    let n = match E::A(D { id: 1 }) {
        E::B => 1,
        _ => 2,
    };
    println!("{}", n);
}
