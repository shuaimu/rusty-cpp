struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

enum E {
    A(D, D),
    B,
}

fn main() {
    let e = E::A(D { id: 1 }, D { id: 2 });
    match e {
        E::A(d, _) => println!("{}", 10),
        E::B => println!("{}", 20),
    }
    println!("{}", 30);
}
