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
    match e {
        E::A(d) => {
            println!("{}", 100);
        }
        E::B => {}
    }
    println!("{}", 200);
    e = E::A(D { id: 2 });
    println!("{}", 300);
}
