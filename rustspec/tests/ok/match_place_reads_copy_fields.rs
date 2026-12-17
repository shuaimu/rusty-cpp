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
    B(bool),
}

fn main() {
    let e = E::A(D { id: 1 }, 7);
    let n = match e {
        E::A(_, k) => k,
        E::B(_) => 0,
    };
    println!("{}", n);
    match e {
        E::A(_, k) => println!("{}", k + 1),
        E::B(b) => println!("{}", b),
    }
    println!("{}", 2);
}
