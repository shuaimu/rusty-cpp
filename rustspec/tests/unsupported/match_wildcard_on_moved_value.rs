struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

enum E {
    V(D),
    W,
}

fn main() {
    let x = E::V(D { id: 1 });
    let y = x;
    match x {
        _ => println!("{}", 0),
    }
    println!("{}", 2);
}
