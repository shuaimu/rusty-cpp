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
    B(D, i32),
}

fn main() {
    let b = Box::new(E::B(D { id: 1 }, 2));
    match *b {
        E::A(d) => println!("{}", 10),
        E::B(_, n) => println!("{}", n),
    }
    println!("{}", 3);
}
