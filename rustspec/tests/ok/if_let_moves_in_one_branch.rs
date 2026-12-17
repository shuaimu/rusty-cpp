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
    let mut i = 0;
    while i < 3 {
        i += 1;
        if let E::A(d) = e {
            println!("{}", d.id + 100);
            e = E::B;
        } else {
            println!("{}", 200);
            e = E::A(D { id: i });
        }
    }
    println!("{}", 300);
}
