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
    let b = Box::new(E::A(D { id: 1 }));
    match *b {
        E::A(d) => println!("{}", 10),
        E::B => println!("{}", 20),
    }
    println!("{}", 30);
    let c = Box::new(E::B);
    match *c {
        E::A(d) => println!("{}", 40),
        E::B => println!("{}", 50),
    }
    println!("{}", 60);
}
