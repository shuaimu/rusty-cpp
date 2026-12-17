struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

fn make(id: i32) -> D {
    println!("{}", 100 + id);
    D { id: id }
}

fn two(a: D, b: D) {
    println!("{}", 0);
}

// Arguments are evaluated left to right.
fn main() {
    two(make(1), make(2));
}
