struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

fn eat(d: D) {
    println!("{}", 10);
}

// After a move, assignment stores without dropping anything.
fn main() {
    let mut x = D { id: 1 };
    eat(x);
    x = D { id: 2 };
    println!("{}", 0);
}
