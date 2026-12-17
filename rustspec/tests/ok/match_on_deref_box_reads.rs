struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

enum E {
    A(D, i32),
    B,
}

fn main() {
    let b = Box::new(E::A(D { id: 1 }, 5));
    match *b {
        E::A(_, n) => println!("{}", n),
        E::B => println!("{}", 20),
    }
    let c = b;
    println!("{}", 30);
}
