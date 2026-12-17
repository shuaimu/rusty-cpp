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
    let mut e = E::A(D { id: 1 });
    e = E::B;
    println!("{}", 10);
    e = E::A(D { id: 2 });
    println!("{}", 20);
    e = E::A(D { id: 3 });
    println!("{}", 30);
}
