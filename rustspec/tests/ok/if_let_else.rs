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
    B(i32),
}

fn main() {
    let e = E::B(4);
    if let E::B(n) = e {
        println!("{}", n);
    } else {
        println!("{}", 0);
    }
    let x = if let E::A(d) = E::A(D { id: 9 }) { 1 } else { 2 };
    println!("{}", x);
    let f = E::A(D { id: 5 });
    if let E::B(n) = f {
        println!("{}", n);
    }
    println!("{}", 6);
}
