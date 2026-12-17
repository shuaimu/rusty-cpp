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
    let mut x = E::A(D { id: 1 });
    x = match x {
        E::A(d) => E::A(D { id: d.id + 10 }),
        E::B => E::B,
    };
    println!("{}", 100);
    x = match x {
        E::A(_) => E::B,
        E::B => E::A(D { id: 3 }),
    };
    println!("{}", 200);
}
