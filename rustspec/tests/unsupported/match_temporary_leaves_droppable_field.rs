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

fn make() -> E {
    E::A(D { id: 1 }, 2)
}

fn main() {
    match make() {
        E::A(_, n) => println!("{}", n),
        E::B => println!("{}", 0),
    }
    println!("{}", 3);
}
